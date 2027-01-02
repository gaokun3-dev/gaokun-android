#!/usr/bin/env bash
# 由build.sh在非开发test构建中加载。
RBE_CACHE_TAG=cache-rbe-17.0
RBE_CACHE_DIR=$W/bazel-remote
BAZEL_PID=

stop_remote_cache() {
    [ -n "$BAZEL_PID" ] || return 0
    local pid=$BAZEL_PID
    BAZEL_PID=
    kill -TERM "$pid"
    wait "$pid"
}

start_remote_cache() {
    rm -rf "$RBE_CACHE_DIR"
    mkdir -p "$RBE_CACHE_DIR"
    restore_build_cache "$RBE_CACHE_DIR" rbe "$RBE_CACHE_TAG"

    bazel-remote --dir "$RBE_CACHE_DIR" --max_size 60 --storage_mode zstd \
        --grpc_address 127.0.0.1:9092 --http_address 127.0.0.1:8080 \
        --enable_endpoint_metrics=false --access_log_level none > "$W/bazel-remote.log" 2>&1 &
    BAZEL_PID=$!
    trap 'stop_remote_cache || true; cleanup_kernel' EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    local deadline=$((SECONDS + 180))
    until curl -fs --noproxy '*' --max-time 2 http://127.0.0.1:8080/status && \
        (exec 3<>/dev/tcp/127.0.0.1/9092); do
        if ! kill -0 "$BAZEL_PID" || (( SECONDS >= deadline )); then
            tail "$W/bazel-remote.log"
            die "bazel-remote启动失败"
        fi
        sleep 1
    done

    # Siso分别限制本地任务与rewrapper任务。两类都在本机运行，合计保持原并发上限。
    local wrapped=$((BUILD_JOBS / 2))
    export NINJA_REMOTE_NUM_JOBS=$wrapped
    BUILD_JOBS=$((BUILD_JOBS - wrapped))
    echo "REAPI local_jobs=$BUILD_JOBS remote_jobs=$wrapped"
    export USE_RBE=true USE_REWRAPPER=true
    export RBE_service=127.0.0.1:9092 RBE_instance=gaokun3
    export RBE_service_no_auth=true RBE_service_no_security=true
    export RBE_exec_strategy=local RBE_remote_accept_cache=true RBE_remote_update_cache=true
    export RBE_log_format=reducedtext
    # build/make/core/rbe.mk自动设置RBE_CXX。Java规则可单独覆盖全局执行策略。
    export RBE_CXX_EXEC_STRATEGY=local
    export RBE_JAVAC=true RBE_R8=true RBE_D8=true RBE_METALAVA=true RBE_TURBINE=true RBE_RUST=true
    export RBE_JAVAC_EXEC_STRATEGY=local RBE_R8_EXEC_STRATEGY=local RBE_D8_EXEC_STRATEGY=local
    export RBE_METALAVA_EXEC_STRATEGY=local RBE_TURBINE_EXEC_STRATEGY=local RBE_RUST_EXEC_STRATEGY=local
}

finish_remote_cache() {
    stop_remote_cache
    du -sh "$RBE_CACHE_DIR"
    [ "$mrc" = 0 ] || return 0
    # 使用reproxy校验依赖并下载成功后的命中数。Rust规则借用clang链接标签。
    RBE_WRITES=$(awk -v RS='' '
        /completion_status:/ {
            tool="other"
            for (i=1; i<=NF; i++) {
                if ($i=="key:" && $(i+1) ~ /^"(compiler|name)"$/ && $(i+2)=="value:") tool=$(i+3)
                if ($i=="key:" && $(i+1)=="\"type\"" && $(i+3)=="\"link\"") tool="rust-link"
            }
            hits[tool]+=($0 ~ /valid_cache_hit:[[:space:]]+true/)
            writes[tool]+=($0 ~ /updated_cache:[[:space:]]+true/)
            calls[tool]++
        }
        END {
            for (t in calls) {
                printf "REAPI %s hits=%d misses=%d writes=%d rate=%.2f%%\n", t, hits[t], calls[t]-hits[t], writes[t], 100*hits[t]/calls[t] > "/dev/stderr"
                total+=calls[t]; hit+=hits[t]; put+=writes[t]
            }
            if (!total || !(hit+put)) exit 1
            printf "REAPI total=%d hits=%d misses=%d writes=%d rate=%.2f%%\n", total, hit, total-hit, put, 100*hit/total > "/dev/stderr"
            print put
        }' "$SRC"/out/soong/rbe/*.rrpl) || die "未检测到有效的REAPI缓存读写"
}

publish_remote_cache() {
    if [ "$CACHE_RESTORED" = 1 ] && [ "$RBE_WRITES" -lt "${GK3_RBE_UPLOAD_MIN_WRITES:-1000}" ]; then
        echo "REAPI L2 upload skipped (writes=$RBE_WRITES)"
    else
        upload_build_cache "$RBE_CACHE_DIR" rbe "$RBE_CACHE_TAG"
    fi
}
