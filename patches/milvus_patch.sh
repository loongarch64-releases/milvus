#!/bin/bash

if [ $# -ne 2 ]; then
    echo "need milvus's path and version"
    exit 1
fi

src=$1
version=$2
major_ver=$(echo "$version" | cut -d. -f1)
minor_ver=$(echo "$version" | cut -d. -f2)
patch_ver=$(echo "$version" | cut -d. -f3)
ver_num=$(( 10#$major_ver * 1000000 + 10#$minor_ver * 1000 + 10#$patch_ver ))

echo "patching milvus..."

# 去掉 rust 版本指定，使用系统包
sed -i "s/set(CARGO_CMD cargo +1.89 build/set(CARGO_CMD cargo build/" "$src/internal/core/thirdparty/tantivy/CMakeLists.txt"

# 修改 conan install，通过 profile 指定 loongarch 环境
sed -i "s/-s compiler.version=\${GCC_VERSION} -s compiler.libcxx=libstdc++11/-pr:b=loongarch -pr:h=loongarch/" "$src/scripts/3rdparty_build.sh"

# 纠正 libmilvus_core.so 路径
sed -i "s/lib\/libmilvus_core.so/lib64\/libmilvus_core.so/" "$src/scripts/setenv.sh"

# 修复 conan openssl 动态库导致的 EVP_md2 符号缺失问题
if [ "$ver_num" -ge 3000000 ]; then
    sed -i 's#"openssl/\*:shared": True#"openssl/\*:shared": False#' "$src/internal/core/conanfile.py"
elif [ "$ver_num" -ge 2006011 ]; then
    sed -i 's#"openssl:shared": True#"openssl:shared": False#' "$src/internal/core/conanfile.py"
fi

# 2.6.16 引入向量化过滤功能，在 xsimd 适配loongarch之前，在loongarch上退回到标量过滤
simdFilterCpp="$src/internal/core/src/exec/expression/SimdFilter.cpp"
if [ "$ver_num" -ge 2006016 ]; then
    sed -i '/#include "SimdFilterImpl.h"/i \
#include <algorithm> \
#if defined(__x86_64__) || defined(__aarch64__)' "$simdFilterCpp"
    sed -i '/#include "SimdFilterImpl.h"/a \
#endif' "$simdFilterCpp"
    sed -i '/^#else$/{N;/\nusing Arch = xsimd::default_arch;$/d;}' "$simdFilterCpp"
    sed -i '/detail::filterChunkImpl<T, Arch>/i \
#if defined(__x86_64__) || defined(__aarch64__)' "$simdFilterCpp"
    sed -i '/detail::filterChunkImpl<T, Arch>/a \
#else \
    if (num_vals <= 0 || size <= 0) { \
	return; \
    } \
    for (int i = 0; i < size; ++i) { \
	if (std::binary_search(vals, vals + num_vals, data[i])) { \
	    bitmap[i / 8] |= static_cast<uint8_t>(1 << (i % 8)); \
	} \
    } \
#endif' "$simdFilterCpp"
    sed -i '/return xsimd::batch<T, Arch>::size;/i \
#if defined(__x86_64__) || defined(__aarch64__)' "$simdFilterCpp"
    sed -i '/return xsimd::batch<T, Arch>::size;/a \
#else \
    return 1; \
#endif' "$simdFilterCpp"
fi

# 修复 HashTable 不完整的标量回退
if [ "$ver_num" -ge 3000000 ]; then
    hashTableCpp="${src}/internal/core/src/exec/HashTable.cpp"
    hashTableH="${src}/internal/core/src/exec/HashTable.h"
    cat > LOONGARCH_PATCH <<'EOF'
namespace {
inline BaseHashTable::TagVector
makeTagVector(uint8_t tag) {
#if XSIMD_WITH_SSE2 || XSIMD_WITH_NEON
    return BaseHashTable::TagVector(tag);
#else
    BaseHashTable::TagVector result;
    result.fill(tag);
    return result;
#endif
}

inline BaseHashTable::MaskType
tagMatchMask(const BaseHashTable::TagVector& left,
             const BaseHashTable::TagVector& right) {
#if XSIMD_WITH_SSE2 || XSIMD_WITH_NEON
    return static_cast<BaseHashTable::MaskType>(
        milvus::toBitMask(left == right));
#else
    BaseHashTable::MaskType mask = 0;
    for (size_t i = 0; i < left.size(); ++i) {
        if (left[i] == right[i]) {
            mask |= static_cast<BaseHashTable::MaskType>(1U << i);
        }
    }
    return mask;
#endif
}
}
EOF
    sed -i '/namespace exec {/r LOONGARCH_PATCH' "${hashTableCpp}"
    rm -f LOONGARCH_PATCH

    sed -i 's/BaseHashTable::TagVector::broadcast/makeTagVector/' "${hashTableCpp}"
    sed -i 's/TagVector::broadcast/makeTagVector/' "${hashTableCpp}"
    sed -i 's/milvus::toBitMask(tagsInTable_ == wantedTags_)/tagMatchMask(tagsInTable_, wantedTags_)/' "${hashTableCpp}"
    sed -i 's/milvus::toBitMask(tagsInTable_ == kEmptyGroup)/tagMatchMask(tagsInTable_, kEmptyGroup)/' "${hashTableCpp}"
    sed -i 's/toBitMask(tags == kEmptyGroup)/tagMatchMask(tags, kEmptyGroup)/' "${hashTableCpp}"
    sed -i '/#pragma once/a\
#include <array>\
#include "common/FastMem.h"' "${hashTableH}"

fi

# --- Arrow loong64 bmi 兜底修复 ---
if [ "$ver_num" -ge 3000000 ]; then
    echo "checking arrow bmi for loong64..."

    # 1. 动态取 Arrow 版本和 module 路径（兼容 milvus-io fork 和 apache 上游）
    arrow_ref=$(awk '/github.com\/(milvus-io|apache)\/arrow-go?\/v[0-9]+ / {print $1" "$2; exit}' "$src/go.mod")
    arrow_mod=$(echo "$arrow_ref" | awk '{print $1}')
    arrow_ver=$(echo "$arrow_ref" | awk '{print $2}')

    if [ -z "$arrow_mod" ] || [ -z "$arrow_ver" ]; then
        echo "warn: arrow module not found in go.mod, skip bmi patch" >&2
    else
        gomodcache="$( cd "$src" && go env GOMODCACHE )"
        if [ -z "$gomodcache" ] || [ ! -d "$gomodcache" ]; then
            echo "GOMODCACHE not found: '$gomodcache'" >&2
            exit 1
        fi

        # 2. 兼容两种路径：milvus-io/arrow/go/v17@v17.0.2 和 apache/arrow-go/v18@v18.x.x
        bmi_dir="$gomodcache/${arrow_mod}@${arrow_ver}/parquet/internal/bmi"

        if [ ! -d "$bmi_dir" ]; then
            echo "Arrow bmi dir not found: $bmi_dir" >&2
            exit 1
        fi

        # 3. 如果上游已经自带 loong64 文件，直接跳过
        if [ -f "$bmi_dir/bitmap_bmi2_loong64.go" ]; then
            echo "arrow bmi already has loong64 fallback, skip"
        else
            if [ ! -f "$bmi_dir/bitmap_bmi2_ppc64le.go" ]; then
                echo "Arrow ppc64le fallback source missing: $bmi_dir" >&2
                exit 1
            fi
            chmod u+w "$bmi_dir"
            cp "$bmi_dir/bitmap_bmi2_ppc64le.go" "$bmi_dir/bitmap_bmi2_loong64.go"
            chmod u+w "$bmi_dir/bitmap_bmi2_loong64.go"
            echo "arrow bmi loong64 fallback injected"
        fi
    fi
fi

echo "milvus patched"

