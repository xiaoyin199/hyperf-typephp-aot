#!/usr/bin/env bash
# ============================================================================
# TypePHP 编译 + 组装可分发目录（Hyperf 项目 AOT 构建脚本模板）
#
# 用法：
#   ./build-dist.sh                  # 默认：全静态编译（--full-static）+ -O2
#   ./build-dist.sh -O0              # 指定优化级别（排错时用，编译快）
#   ./build-dist.sh -O3 --lto        # 最高优化 + 链接时优化（LTO，编译慢、产物最快）
#   ./build-dist.sh --debug          # debug 模式（关优化、带调试符号）
#   ./build-dist.sh --no-full-static # 退回动态链接模式（需随包带 typephp-lib）
#   ./build-dist.sh --embed          # 把 vendor/app/core 嵌入二进制（dist 不再带 vendor）
#   ./build-dist.sh --bundle         # 单文件分发：config/public/字体/scan.cache 也嵌入，
#                                    # 首次启动自动物化到 exe 同级目录（隐含 --embed）
#   ./build-dist.sh --aot-check      # 只跑项目编译规范闸门（CI/提交前），不编译
#   除 --no-full-static / --embed 外，所有参数原样透传给 tpc.php
#
# 前置依赖：
#   - php cli（Zend，用于引导 Hyperf 生成代理类）+ 项目 .env 可用
#   - TypePHP 工具链（约定布局）：$TYPEPHP_HOME/{php{ver},phpx{ver},bin/g++,swoole-typephp}，
#     TYPEPHP_HOME 缺省 ~/.typephp。遵循约定即可零参数使用；不遵循则用 TYPEPHP_SRC 指向
#     自己的源码目录，或用 TPC_BIN 直接指定编译器。任意一项都可用
#     TYPEPHP_HOME/TYPEPHP_SRC/PHP_BIN/PHP_HOME/PHPX_HOME/PHPX_CC/TPC_BIN/TPC_WRAPPER 覆盖
#   - python3（给 dist 副本打 Hyperf 兼容补丁）
#   - --embed 额外要求：构建 PHP 带 Zend OPcache（php -m | grep -i opcache），
#     且 PHP 版本/ZTS 必须与运行时一致；首次构建要为全部 vendor 生成 opcode，耗时较长，
#     后续构建复用 build/typephp/cache（脚本会保留该目录）
#   - 全静态模式额外需要：clang（宿主）+ SDK 位于 ~/.typephp/phpx{ver}/full-static/sdk
#     （SDK 构建/获取见 typephp-hyperf-notes.md「全静态编译」一节）
#
# 执行流程（每步出错即中止）：
#   0. AOT 规范闸门：扫描 app/core/bin/aot 的禁用写法（见 SKILL.md 第一节）
#   1. php bin/hyperf.php list  生成 Hyperf 代理类（runtime/container/proxy/）
#   2. 扫描 app/core 下含 #[Inject] 的类，原地重写 typephp.yml 的
#      # __PROXY_SOURCES_BEGIN/END__ 与 # __PROXY_IGNORE_BEGIN/END__ 标记区
#      （代理进 sources 参与编译、原类进 ignore 防同名冲突；标记区外手写内容不动，
#        幂等，可反复执行）
#   3. tpc.php 全量编译 → build/$APP_NAME（每次全量，无增量缓存）
#   4. 组装 build/dist/：二进制 + ignore 清单文件（Zend 运行时加载）+ vendor
#      （已编译的类/接口剔除、trait 保留）+ .env + 运行时共享库 + start.sh，
#      并对 dist 副本打 Scanner/ProxyManager 两个 AOT 兼容补丁（不动开发树）
#      --embed 时 vendor/app/core 的 PHP 已在二进制里，dist 只留 config/、composer.json/lock、
#      验证码字体底图、public/、.env、scan.cache（不再复制 app/core PHP）
#   5. 清理编译中间产物（build/typephp、build/$APP_NAME、*.rsp）
#      --embed 模式保留 build/typephp/cache 以复用 vendor opcode 缓存
#
# 产物：
#   build/dist/ 整个目录拷走即可运行（业务源码已编译进二进制，不含 app/core 源文件）：
#     cd dist && ./start.sh        # 自动设置 LD_LIBRARY_PATH 后启动
#   改端口：config/autoload/server.php；改环境：.env
#
# 注意：
#   - typephp.yml 两个 BEGIN/END 标记区由本脚本维护，不要手改
#   - dist 里运行的是 AOT 二进制，Zend 下 php bin/hyperf.php 在 dist 里不可用
#   - 兼容性台账与排障记录见 typephp-hyperf-notes.md
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")"

START_TS=$(date +%s)   # 构建耗时统计（结尾输出）

DIST=build/dist
# 二进制名：优先环境变量，其次 typephp.yml 的 name，最后 my_app
if [ -z "${APP_NAME:-}" ] && [ -f typephp.yml ]; then
    APP_NAME=$(awk '/^name:[[:space:]]*/{sub(/^name:[[:space:]]*/,""); print; exit}' typephp.yml)
fi
APP_NAME="${APP_NAME:-my_app}"
# 默认全静态编译（--full-static）：二进制内含 PHP 内核（musl 静态链接），
# 零依赖分发、不再随包复制 typephp-lib。传 --no-full-static 退回动态链接模式
# （需随包带 typephp-lib 的 libphp.so/libphpx.so，目标机有 glibc 版本要求）。
# 其余参数原样透传给 tpc.php（-O 0-3 / --lto / --debug / --profile 等）；不传时默认 -O2
FULL_STATIC=true
EMBED=false
BUNDLE=false
AOT_CHECK_ONLY=false
# --bundle 资源清单（按项目改，空格分隔；目录递归）：
#   BUNDLE_EXTRA_PATHS   额外运行时资源（字体/底图等；通常已在 ./app 里，无需重复）
#   BUNDLE_PUBLIC_PATHS  public 下需要随包的只读子目录（上传目录不要放进来）
#   BUNDLE_EXCLUDE_PATHS 明确排除的路径前缀
BUNDLE_EXTRA_PATHS="${BUNDLE_EXTRA_PATHS:-app/Util/Captcha}"
BUNDLE_PUBLIC_PATHS="${BUNDLE_PUBLIC_PATHS:-public/downloads public/images}"
BUNDLE_EXCLUDE_PATHS="${BUNDLE_EXCLUDE_PATHS:-public/attachment}"
ARGS=()
for a in "$@"; do
    case "$a" in
        --no-full-static) FULL_STATIC=false ;;
        --embed) EMBED=true ;;
        --bundle) BUNDLE=true; EMBED=true ;;
        --aot-check) AOT_CHECK_ONLY=true ;;
        *) ARGS+=("$a") ;;
    esac
done
[ ${#ARGS[@]} -eq 0 ] && ARGS=(-O2)
if [ "$FULL_STATIC" = "true" ]; then OPT=(--full-static "${ARGS[@]}"); else OPT=("${ARGS[@]}"); fi

# ── 项目编译规范闸门（TypePHP 官方约束）──────────────────────────────
# 上游 TypePHP 是唯一标准：项目代码适配编译器，不改 typephp 源码、不打本地补丁。
# 这里只固化几条“编译器不会给出友好报错、但会导致编译失败或语义错误”的写法；
# 命中任意一条直接阻断构建。确需保留的行在行尾加 `// aot-ok` 注释豁免。
# 单独执行：./build-dist.sh --aot-check
aot_compat_check() {
    local roots=() failed=0
    for d in app core bin aot; do [ -d "$d" ] && roots+=("$d"); done
    if [ ${#roots[@]} -eq 0 ]; then
        echo '==> AOT 规范检查：未发现 app/core/bin/aot 目录，跳过'
        return 0
    fi

    local rule_pattern rule_desc hits
    while IFS='|' read -r rule_desc rule_pattern; do
        [ -z "$rule_pattern" ] && continue
        hits=$(grep -rnE --include='*.php' "$rule_pattern" "${roots[@]}" 2>/dev/null | grep -v 'aot-ok' || true)
        if [ -n "$hits" ]; then
            echo "  ✗ ${rule_desc}" >&2
            echo "$hits" | sed 's/^/      /' >&2
            failed=1
        fi
    done <<'RULES'
eval() 被 TypePHP 禁止|eval[[:space:]]*\(
func_get_args()/func_num_args() 语义与 Zend 不一致，改用显式 ...$args|func_(get|num)_args[[:space:]]*\(
extract() 被 TypePHP 禁止|extract[[:space:]]*\(
可变变量 $$ 被 TypePHP 禁止|\$\$[A-Za-z_]
保留转换方法 toInt/toFloat/toString/toBool/toArray 不允许带参数|function[[:space:]]+(toInt|toFloat|toString|toBool|toArray)[[:space:]]*\([^)]
Closure::bind/bindTo/call 被 TypePHP 禁止|Closure::bind[[:space:]]*\(|::bindTo[[:space:]]*\(|Closure::call[[:space:]]*\(
toRef() 仅 TypePHP 可用，双跑项目禁止|->toRef[[:space:]]*\(
strict_types=0 被 TypePHP 禁止|declare[[:space:]]*\([[:space:]]*strict_types[[:space:]]*=[[:space:]]*0
数组 null 键会被当成追加，必须显式判断|\$[A-Za-z_][A-Za-z0-9_]*\[[[:space:]]*null[[:space:]]*\]
RULES

    if [ "$failed" -ne 0 ]; then
        echo '==> AOT 规范检查未通过：请按上方提示改写（确需保留的行加 // aot-ok 并说明原因）' >&2
        return 1
    fi
    echo "==> AOT 规范检查通过（${roots[*]}）"
    return 0
}

aot_compat_check || exit 1
if [ "$AOT_CHECK_ONLY" = "true" ]; then
    exit 0
fi

# ── TypePHP 工具链定位（跟随当前 php 版本，逻辑同 .zshrc 的 typephp()）────
# 从 php 取版本号（如 84/85），自动选用 ~/.typephp 下对应版本的工具链；
# 换 php 版本（changephp）后无需改脚本。任意路径可用同名环境变量覆盖。
PHP_BIN="${PHP_BIN:-php}"
TYPEPHP_HOME="${TYPEPHP_HOME:-$HOME/.typephp}"
TYPEPHP_SRC="${TYPEPHP_SRC:-$TYPEPHP_HOME/swoole-typephp}"
PHP_VER=$("$PHP_BIN" -r 'echo PHP_MAJOR_VERSION . PHP_MINOR_VERSION;')
export PHP_HOME="${PHP_HOME:-$TYPEPHP_HOME/php$PHP_VER}"
export PHPX_HOME="${PHPX_HOME:-$TYPEPHP_HOME/phpx$PHP_VER}"
export PHPX_CC="${PHPX_CC:-$TYPEPHP_HOME/bin/g++}"
# 编译器定位：显式 TPC_BIN > TPC_WRAPPER > PATH 中的 typephp > PATH 中的 tpc > $TYPEPHP_SRC
# 注意：shell 函数（.zshrc 里的 typephp）在非交互 bash 中不可见，需要落成 PATH 里的可执行脚本。
if [ -z "${TPC_BIN:-}" ]; then
    if [ -n "${TPC_WRAPPER:-}" ]; then
        TPC_BIN="$TPC_WRAPPER"
        echo "==> 使用 TPC_WRAPPER：$TPC_BIN"
    elif command -v typephp >/dev/null 2>&1; then
        TPC_BIN="$(command -v typephp)"
        echo "==> 使用 PATH 中的 typephp 封装：$TPC_BIN"
    elif command -v tpc >/dev/null 2>&1; then
        TPC_BIN=tpc
    elif [ -x "$TYPEPHP_SRC/bin/tpc.php" ]; then
        TPC_BIN="$TYPEPHP_SRC/bin/tpc.php"
        echo "==> PATH 中没有 typephp/tpc，自动使用 $TPC_BIN（可用 TPC_BIN/TYPEPHP_SRC 覆盖）"
    else
        TPC_BIN=tpc
    fi
fi
for p in "$PHP_HOME" "$PHPX_HOME" "$PHPX_CC"; do
    [ -e "$p" ] || { echo "错误：TypePHP 工具链缺失：$p（当前 php $PHP_VER，可用 PHP_HOME/PHPX_HOME/PHPX_CC/TPC_BIN 覆盖）" >&2; exit 1; }
done
if [[ "$TPC_BIN" == */* ]]; then
    [ -e "$TPC_BIN" ] || { echo "错误：编译器不存在：$TPC_BIN" >&2; exit 1; }
else
    command -v "$TPC_BIN" >/dev/null || { echo "错误：PATH 中找不到 $TPC_BIN（或用 TPC_BIN 指定 tpc.php 路径）" >&2; exit 1; }
fi
# 编译步骤固定跑在 PHP_HOME 上（tpc.php 的 shebang 是 `env php`）。不能全局改 PATH：
# 前面的 `bin/hyperf.php list` 需要系统 php 的 swoole/pdo_mysql/redis 扩展。
TPC_RUN=("$TPC_BIN")
if [ -x "$PHP_HOME/bin/php" ]; then
    if [[ "$TPC_BIN" == *.php ]]; then
        TPC_RUN=("$PHP_HOME/bin/php" "$TPC_BIN")
    elif TPC_PATH=$(command -v "$TPC_BIN" 2>/dev/null) && head -n1 "$TPC_PATH" | grep -q 'php'; then
        TPC_RUN=("$PHP_HOME/bin/php" "$TPC_PATH")
    fi
fi
echo "==> 工具链：php $PHP_VER，PHP_HOME=$PHP_HOME"

# ── --embed 前置条件：typephp 官方 #200 修复 ─────────────────────────
# issue #200（embedded-files 下 compact/extract/get_defined_vars 丢 CV）已由官方
# “原生 opcode 编译 + 缓存失效修复”接管（commit e5fd0b38，随后合入 master）。
# 只支持这一条路径：工具链必须包含该修复，不再维护任何本地补丁。
if [ "$EMBED" = "true" ]; then
    TPC_SRC_DIR=''
    if [[ "$TPC_BIN" == *.php ]]; then
        TPC_SRC_DIR="$(cd "$(dirname "$TPC_BIN")/.." 2>/dev/null && pwd)"
    elif TPC_PATH=$(command -v "$TPC_BIN" 2>/dev/null) && [[ "$TPC_PATH" == *.php ]]; then
        TPC_SRC_DIR="$(cd "$(dirname "$TPC_PATH")/.." 2>/dev/null && pwd)"
    fi
    if [ -z "$TPC_SRC_DIR" ] || [ ! -d "$TPC_SRC_DIR/src/Build" ]; then
        TPC_SRC_DIR="$TYPEPHP_SRC"
    fi
    # 源码可定位时必须含官方修复；非源码安装无法探测，交由工具链版本保证。
    if [ -d "$TPC_SRC_DIR/src/Build" ]; then
        if [ ! -f "$TPC_SRC_DIR/src/Build/EmbeddedOpcodeCompiler.php" ]; then
            echo "错误：当前 typephp 缺少官方 #200 修复（未找到 src/Build/EmbeddedOpcodeCompiler.php）。" >&2
            echo "      请升级到含该修复的 typephp（commit e5fd0b38 起，合入 master 后随版本发布）。" >&2
            exit 1
        fi
        echo "==> embedded-files：官方原生 opcode 编译（typephp #200 修复已就位）"
    fi
fi

# ── Hyperf Scanner/ProxyManager AOT 兼容补丁 ──────────────────────────
# 参数：vendor 根目录。非 embed 模式补 build/dist/vendor 副本；
# embed 模式必须补开发树 vendor——嵌入的 opcode 来自开发树，dist 里没有 vendor。
# embed 构建前备份、编译后原样还原（trap 兜底），不改变开发树最终内容。
patch_vendor_aot() {
    python3 - "$1" << 'PYEOF'
import sys

root = sys.argv[1].rstrip('/')

# 补丁②：TypePHP AOT 类是 internal class，getFileName() 返回 false，原版 Scanner
# 直接 lastModified(false) 抛 TypeError；同时 Finder 扫不到无源文件的 AOT 类，
# 把预声明的 internal 类补进扫描集。
p = root + '/hyperf/di/src/Annotation/Scanner.php'
s = open(p, encoding='utf-8').read()
old = """        foreach ($classes as $className => $reflectionClass) {
            $reflectionClassMap[$className] = $reflectionClass->getFileName();
            if ($this->filesystem->lastModified($reflectionClass->getFileName()) >= $lastCacheModified) {"""
new = """        // TypePHP AOT 补丁②：AOT 类在磁盘上没有源文件，Finder 扫描不到，
        // 注解（#[Cacheable] 等）无法收集；这里把预声明的 internal 类直接补充进扫描集
        foreach (get_declared_classes() as $aotClass) {
            if (! isset($classes[$aotClass])) {
                try {
                    $aotRef = new \\ReflectionClass($aotClass);
                    if ($aotRef->isInternal() && $aotRef->getFileName() === false) {
                        $classes[$aotClass] = $aotRef;
                    }
                } catch (\\Throwable $e) {
                }
            }
        }

        foreach ($classes as $className => $reflectionClass) {
            $refFileName = $reflectionClass->getFileName();
            if ($fileNameIsFalse = ($refFileName === false)) {
                // TypePHP AOT 类是 internal class，getFileName() 返回 false，跳过缓存比对直接收集注解
                $refFileName = '';
            }
            $reflectionClassMap[$className] = $refFileName;
            if ($fileNameIsFalse || $this->filesystem->lastModified($refFileName) >= $lastCacheModified) {"""
if old in s:
    open(p, 'w', encoding='utf-8').write(s.replace(old, new))
    print('patched:', p)
else:
    print('SKIP（已修补过或上游已变更）:', p)

# 补丁③：AOT 类已预声明为 internal class，无法生成代理也无源文件可读，ProxyManager 直接跳过
p3 = root + '/hyperf/di/src/Aop/ProxyManager.php'
s3 = open(p3, encoding='utf-8').read()
old3 = """        $ast = new Ast();
        foreach ($proxies as $className => $aspects) {
            $proxyFiles[$className] = $this->putProxyFile($ast, $className);
        }"""
new3 = """        $ast = new Ast();
        foreach ($proxies as $className => $aspects) {
            // TypePHP AOT 补丁：AOT 类已预声明为 internal class，无源文件也无法被代理，跳过
            try {
                if ((new \\ReflectionClass($className))->isInternal()) {
                    continue;
                }
            } catch (\\Throwable $e) {
            }
            $proxyFiles[$className] = $this->putProxyFile($ast, $className);
        }"""
if old3 in s3:
    open(p3, 'w', encoding='utf-8').write(s3.replace(old3, new3))
    print('patched:', p3)
else:
    print('SKIP（已修补过或上游已变更）:', p3)
PYEOF
}

VENDOR_PATCH_FILES=(
    vendor/hyperf/di/src/Annotation/Scanner.php
    vendor/hyperf/di/src/Aop/ProxyManager.php
)
VENDOR_PATCH_BAK=build/aot-vendor-patch-bak
restore_vendor_patch() {
    [ -d "$VENDOR_PATCH_BAK" ] || return 0
    local f
    for f in "${VENDOR_PATCH_FILES[@]}"; do
        [ -f "$VENDOR_PATCH_BAK/$f" ] && cp -a "$VENDOR_PATCH_BAK/$f" "$f"
    done
    rm -rf "$VENDOR_PATCH_BAK"
}

# ── Hyperf 代理类接管 #[Inject]（AOT 适配核心机制）────────────────────
# AOT 类是预声明的 internal class，运行时 Hyperf 代理无法顶替，#[Inject] 静默失效。
# 解法：编译前生成代理类（同 FQCN 全量拷贝 + 构造函数注入逻辑），代理类参与编译、
# 原类移入 ignore（Zend 运行时只用它收集注解，永远不会被 autoload 顶替已声明类）。
# 任意命令即可触发框架引导完成扫描与代理生成，无需启动服务器。
echo "==> 生成 Hyperf 代理类（$PHP_BIN bin/hyperf.php list）"
rm -rf runtime/container
"$PHP_BIN" bin/hyperf.php list > /dev/null

# TypePHP AOT 兼容：Hyperf 生成的代理构造函数用 func_get_args() 转发实参，
# AOT 类是 internal class，动态取参直接抛 "Cannot call func_get_args() dynamically"。
# 代理构造函数没有声明参数，容器只会传入零个实参，等价改写为显式无参调用。
find runtime/container/proxy -name '*.proxy.php' -type f -exec \
  sed -i 's/parent::__construct(\.\.\.func_get_args());/parent::__construct();/' {} +

# 同理，代理里的 compact(['x']) 在 AOT 下会抛 "Cannot call compact() dynamically"，
# 展开成 ['x' => $x] 显式数组。
python3 - <<'PYEOF'
import glob
import re

pattern = re.compile(r"compact\(\[([^\]]*)\]\)")


def expand(match):
    names = [n.strip().strip("'\"") for n in match.group(1).split(',') if n.strip()]
    return "[" + ", ".join(f"'{n}' => ${n}" for n in names) + "]"


for file in glob.glob('runtime/container/proxy/*.proxy.php'):
    source = open(file, encoding='utf-8').read()
    rewritten = pattern.sub(expand, source)
    if rewritten != source:
        open(file, 'w', encoding='utf-8').write(rewritten)
PYEOF

# 动态调整编译清单：扫描 app/core 中含 #[Inject] 的文件，
# 其代理加入 sources、原文件加入 ignore。原地更新 typephp.yml 的
# BEGIN/END 标记区（幂等：先清空标记区再写入），标记区以外的手写内容不动。
YML=typephp.yml
sed -i '/^# __PROXY_SOURCES_BEGIN__$/,/^# __PROXY_SOURCES_END__$/{/^# __PROXY_/!d}' "$YML"
sed -i '/^# __PROXY_IGNORE_BEGIN__$/,/^# __PROXY_IGNORE_END__$/{/^# __PROXY_/!d}' "$YML"
PROXY_SOURCES=("vendor/hyperf/di/src/Aop/ProxyTrait.php" "vendor/hyperf/di/src/Aop/PropertyHandlerTrait.php")
PROXY_IGNORES=()
while IFS= read -r f; do
  # app/Service/UserService.php → runtime/container/proxy/App_Service_UserService.proxy.php
  proxy="runtime/container/proxy/$(echo "${f%.php}" | sed 's:/:_:g; s:^app:App:; s:^core:Core:').proxy.php"
  if [ ! -f "$proxy" ]; then
    echo "!! $f 含 #[Inject] 但代理未生成：$proxy" >&2
    exit 1
  fi
  PROXY_SOURCES+=("$proxy")
  PROXY_IGNORES+=("$f")
  echo "    代理接管: $f"
done < <(grep -rlE '^[[:space:]]*#\[Inject' app/ core/ --include='*.php')
for p in "${PROXY_SOURCES[@]}"; do sed -i "/^# __PROXY_SOURCES_BEGIN__$/a\\  - ./$p" "$YML"; done
for f in ${PROXY_IGNORES[@]+"${PROXY_IGNORES[@]}"}; do sed -i "/^# __PROXY_IGNORE_BEGIN__$/a\\  - ./$f" "$YML"; done

# AOP 切面代理（#[ParamFormat]、#[Cacheable] 等注解）同样必须参与编译：
# 代理文件里含 __proxyCall。按代理内的 namespace/class 反查 app|core 原类，
# 一并纳入上面的标记区（新增注解类零配置自动接管）。
AOP_SOURCES=()
AOP_IGNORES=()
while IFS=$'\t' read -r proxy src; do
  AOP_SOURCES+=("$proxy")
  AOP_IGNORES+=("$src")
done < <("$PHP_BIN" -r '
foreach (glob("runtime/container/proxy/*.proxy.php") as $file) {
    $code = file_get_contents($file);
    if (! str_contains($code, "__proxyCall")) {
        continue;
    }
    if (! preg_match("/^namespace\s+([^;]+);/m", $code, $ns)) {
        continue;
    }
    if (! preg_match("/^(?:abstract\s+|final\s+)?class\s+(\w+)/m", $code, $cl)) {
        continue;
    }
    $fqcn = trim($ns[1]) . "\\" . $cl[1];
    $src = match (true) {
        str_starts_with($fqcn, "App\\") => "app/" . str_replace("\\", "/", substr($fqcn, 4)) . ".php",
        str_starts_with($fqcn, "Core\\") => "core/" . str_replace("\\", "/", substr($fqcn, 5)) . ".php",
        default => "",
    };
    if ($src !== "" && file_exists($src)) {
        echo $file, "\t", $src, "\n";
    }
}
')
contains() {
  local needle="$1"
  shift
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}
for i in "${!AOP_SOURCES[@]}"; do
  p="${AOP_SOURCES[$i]}"
  f="${AOP_IGNORES[$i]}"
  if contains "$p" ${PROXY_SOURCES[@]+"${PROXY_SOURCES[@]}"}; then continue; fi
  PROXY_SOURCES+=("$p")
  PROXY_IGNORES+=("$f")
  echo "    切面代理接管: $f"
  sed -i "/^# __PROXY_SOURCES_BEGIN__$/a\\  - ./$p" "$YML"
  sed -i "/^# __PROXY_IGNORE_BEGIN__$/a\\  - ./$f" "$YML"
done

BUILD_YML="$YML"
cleanup_all() {
    if [ "$EMBED" = "true" ]; then restore_vendor_patch; fi
    if [ "$BUNDLE" = "true" ]; then
        # 恢复开发树的 scan.cache（编译前为嵌入临时清空过 [1]/[2] 映射）
        if [ -f build/bundle/scan.cache.orig ]; then
            mv -f build/bundle/scan.cache.orig runtime/container/scan.cache
        fi
        clear_bundle_state
    fi
    return 0
}
if [ "$BUNDLE" = "true" ]; then
    clear_bundle_state() {
        awk '
            /^# __BUNDLE_SOURCES_BEGIN__$/ { print; skip=1; next }
            /^# __BUNDLE_SOURCES_END__$/ { skip=0; print; next }
            skip { next }
            { print }
        ' "$YML" > "$YML.tmp" && mv "$YML.tmp" "$YML"
        rm -rf build/bundle
    }
    trap cleanup_all EXIT INT TERM
    # 单文件分发：把 config/public/字体/scan.cache 等运行期资源也交给 embedded-files 归档。
    # 归档 key 是构建期绝对路径，入口用 __DIR__ 拼路径读取（不能用运行期 BASE_PATH）。
    # 物化清单编译进二进制，首启由 bin/typephp_main.php 写到 exe 同级目录。
    mkdir -p build/bundle
    BUNDLE_VERSION="$(date +%Y%m%d%H%M%S)-$(git rev-parse --short HEAD 2>/dev/null || echo local)"
    {
        echo '<?php'
        echo '// 由 build-dist.sh --bundle 生成，构建结束删除，请勿手改'
        echo 'return ['
        echo "    'version' => '${BUNDLE_VERSION}',"
        echo '    // 版本变化时强制覆盖的资源（只读）'
        echo "    'force' => ["
        find $BUNDLE_EXTRA_PATHS $BUNDLE_PUBLIC_PATHS runtime/container/scan.cache composer.json composer.lock \
            -type f $(for e in $BUNDLE_EXCLUDE_PATHS; do printf -- "-not -path '%s/*' " "$e"; done) \
            2>/dev/null | sort | sed "s#^#        '#; s#\$#',#"
        echo '    ],'
        echo '    // 用户可修改的配置：已存在则不覆盖'
        echo "    'config' => ["
        find config -type f 2>/dev/null | sort | sed "s#^#        '#; s#\$#',#"
        echo '    ],'
        echo '];'
    } > build/bundle/manifest.php
    # --bundle 时 scan.cache 会被原样嵌入，运行期必须走 SCAN_CACHEABLE=true 直接反序列化
    # （AOT 类没有源文件/attributes，重扫拿不到注解，还会去扫 vendor 里的 trait 报错）。
    # 缓存里的 [1] 代理映射、[2] 切面映射是构建机绝对路径，嵌入前清空，编译后还原开发树。
    if [ -f runtime/container/scan.cache ]; then
        cp runtime/container/scan.cache build/bundle/scan.cache.orig
        "$PHP_BIN" -r '
$f = $argv[1];
$c = unserialize(file_get_contents($f));
$c[1] = [];
$c[2] = [];
file_put_contents($f, serialize($c));
' runtime/container/scan.cache
    fi
fi
if [ "$EMBED" = "true" ]; then
    # embedded-files 让 TypePHP 把普通文件原样归档、把未 AOT 的 PHP 编译成 opcode，
    # 运行时按构建期绝对路径查表。vendor 必须整体嵌入（Composer autoload 的类映射
    # 由 vendor/composer 内的 __DIR__ 计算，换机器后仍指向构建期路径）；
    # app/core 一并嵌入，保证 Composer classmap 对 ignore 清单里的类也能命中。
    # config 不能嵌入：Hyperf 用 Symfony Finder 遍历目录加载 config/autoload；
    # public/attachment、.env、日志仍需真实可写目录。
    BUILD_YML="typephp.embed.yml"
    cp "$YML" "$BUILD_YML"
    cat >> "$BUILD_YML" <<'EOF'

# 由 build-dist.sh --embed 生成，构建结束自动删除
embedded-files:
  - ./vendor
  - ./app
  - ./core
EOF
    if [ "$BUNDLE" = "true" ]; then
        {
            echo '  - ./config'
            for p in $BUNDLE_PUBLIC_PATHS runtime/container/scan.cache build/bundle/manifest.php composer.json composer.lock; do
                echo "  - ./$p"
            done
        } >> "$BUILD_YML"
    fi
fi

echo '==> 编译 TypePHP 二进制'
if [ "$EMBED" = "true" ]; then
    # 上次构建异常退出时可能遗留补丁，先还原再重新备份
    restore_vendor_patch
    for f in "${VENDOR_PATCH_FILES[@]}"; do
        mkdir -p "$VENDOR_PATCH_BAK/$(dirname "$f")"
        cp -a "$f" "$VENDOR_PATCH_BAK/$f"
    done
    echo '==> 临时应用 Hyperf 兼容补丁到开发树 vendor（编译后还原）'
    patch_vendor_aot vendor

    # embed 的 OPcache 已静态编入二进制，官方 #200 修复仍会把 zend_extension=opcache
    # 写进编译 INI；该行只会产生 "Failed loading Zend extension" 启动告警，且告警
    # 进 stdout 会让官方版本校验误判为 "Build PHP version changed"。同时 embed SAPI
    # 默认把错误打到 stdout，官方“无法编译的 vendor 文件自动跳过”逻辑依赖 stderr。
    # 因此在编译器专用的空 scan 目录放一份 INI：启动告警关闭、运行期错误走 stderr。
    SCAN_DIR="build/typephp/cache/opcache/php-ini-scan-empty"
    mkdir -p "$SCAN_DIR"
    printf 'display_startup_errors=0\ndisplay_errors=stderr\n' > "$SCAN_DIR/00-suppress-startup.ini"
fi
"${TPC_RUN[@]}" "$BUILD_YML" "${OPT[@]}"
[ "$BUILD_YML" = "$YML" ] || rm -f "$BUILD_YML"
cleanup_all
trap - EXIT INT TERM

echo '==> 组装分发目录 build/dist/'
# 清 dist 前先停掉正在运行的旧实例：否则 pid 文件随目录被删，旧进程成孤儿占着端口，
# 新实例 start.sh 将因端口冲突启动失败
OLD_PID_FILE="$DIST/runtime/hyperf.pid"
if [ -f "$OLD_PID_FILE" ]; then
    OLD_PID=$(cat "$OLD_PID_FILE")
    if kill -0 "$OLD_PID" 2>/dev/null; then
        echo "    停止旧实例（pid $OLD_PID）"
        kill "$OLD_PID"
        for _ in $(seq 1 20); do kill -0 "$OLD_PID" 2>/dev/null || break; sleep 0.5; done
        kill -0 "$OLD_PID" 2>/dev/null && { echo '    优雅停止超时，强制结束'; kill -9 "$OLD_PID"; sleep 1; }
    fi
fi
rm -rf "$DIST"
mkdir -p "$DIST"

# 二进制放分发根目录（入口会自动识别同目录布局）
cp "build/$APP_NAME" "$DIST/$APP_NAME"

# 只复制生成清单中 ignore 的文件（这些由 Zend 运行时加载）；
# --embed 时 app/core 里未编译的 PHP 已生成 opcode 写进二进制，不再复制；
# config/ 不能嵌入（Hyperf 用 Symfony Finder 遍历目录加载），必须留在磁盘。
if [ "$BUNDLE" = "true" ]; then
    # 单文件分发：config/public/字体/scan.cache/composer.* 已编入二进制，
    # 由入口首启物化；dist 只留二进制 + .env（敏感配置不编进二进制）。
    echo '==> --bundle：资源已编入二进制，首启自动物化，dist 保留二进制 + .env + php.ini + start.sh'
    cp .env "$DIST/"
else
echo '==> 复制 ignore 清单内的文件（保持目录结构）'
awk '/^ignore:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^  - \.\//{sub(/^  - \.\//,""); print}' "$YML" \
  | while read -r f; do
      if [ "$EMBED" = "true" ]; then
        case "$f" in
          config/*) ;;
          *) continue ;;
        esac
      fi
      # 代理接管的原类跳过不复制：类已被代理版 AOT 预声明为 internal class，
      # autoload 永不触发，dist 里这份原文件没有任何加载路径
      for g in ${PROXY_IGNORES[@]+"${PROXY_IGNORES[@]}"}; do
        [ "$f" = "$g" ] && continue 2
      done
      # ignore 清单里的文件全部随包复制：scan.cache 中的注解可能在启动时实例化它们
      # （如 #[Command] 脚手架），缺文件会导致启动直接失败。
      mkdir -p "$DIST/$(dirname "$f")"
      cp "$f" "$DIST/$f"
    done

# 运行期资源（非 PHP 文件，不参与编译也不进 ignore 清单，但业务运行时要读）：
# 默认是点选验证码的字体/底图；按项目用 BUNDLE_EXTRA_PATHS 覆盖
for p in $BUNDLE_EXTRA_PATHS; do
    [ -e "$p" ] || continue
    mkdir -p "$DIST/$(dirname "$p")"
    cp -r "$p" "$DIST/$p"
done

# vendor 默认整个运行时加载；--embed 时已全部写入二进制，dist 不再复制。
# 非 embed 模式：sources 里显式拉入编译的 vendor 文件/目录中，类/接口编译后已
# 预声明为 internal class，可从 dist 副本剔除；但 trait 只在编译期组合、运行时不
# 注册（官方文档明确），Zend 加载的类 use 时仍需源文件——保留不删。
if [ "$EMBED" = "true" ]; then
    echo '==> --embed：vendor/app/core 已编入二进制，dist 跳过 vendor 复制'
else
    cp -r vendor "$DIST/"
fi
# public 只带静态资源（downloads/images 等）：attachment 是运行期上传目录
# （file.php 的 local root），开发机里是真实测试文件，必须排除，避免体积膨胀和数据泄漏。
mkdir -p "$DIST/public/attachment"
tar -C public --exclude=attachment -cf - . | tar -C "$DIST/public" -xf -
if [ "$EMBED" != "true" ]; then
    awk '/^sources:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^  - \.\/vendor\//{sub(/^  - \.\//,""); print}' "$YML" \
      | while read -r p; do
          if [ -d "$DIST/$p" ]; then
            find "$DIST/$p" -name '*.php' -type f | while read -r f; do
              grep -qE '^trait ' "$f" || rm -f "$f"
            done
            find "$DIST/$p" -depth -type d -empty -delete
          elif [ -f "$DIST/$p" ]; then
            grep -qE '^trait ' "$DIST/$p" || rm -f "$DIST/$p"
          fi
        done
fi
# composer.lock/json 不是装饰文件：Hyperf\Support\Composer 启动时会读 lock 的 extra
# 来加载 ConfigProvider，缺任一都会直接启动失败。
cp .env composer.json composer.lock "$DIST/"

# runtime/ 里的日志、pid、proxy 等运行期产物不随包分发；唯独 scan.cache 必须带上：
# AOT 类是 internal class，运行时反射不到注解，只能靠这份构建期扫描结果还原
# AnnotationCollector/AspectCollector（配合上面的 SCAN_CACHEABLE=true）。
mkdir -p "$DIST/runtime/container"
cp runtime/container/scan.cache "$DIST/runtime/container/scan.cache"
# 缓存里 [1] 代理文件映射、[2] 切面代理映射都是构建机的绝对路径，分发后无意义
# （AOT 类启动即已声明，不会走 autoload；Scanner 反序列化只读 [0] 注解数据）。
# 清空后包可拷到任意路径运行，不携带构建机路径。
"$PHP_BIN" -r '
$f = $argv[1];
$c = unserialize(file_get_contents($f));
$c[1] = [];
$c[2] = [];
file_put_contents($f, serialize($c));
' "$DIST/runtime/container/scan.cache"
fi

# dist 默认守护模式运行（Swoole 自带 daemonize，无需 nohup）；改端口编辑 dist/.env 的 HTTP_PORT。
# SERVER_DAEMONIZE 同时被 start.sh 和 config/autoload/server.php 读取：
#   true  = 后台守护，./start.sh 启动后立即返回；
#   false = 前台运行，Ctrl+C 停止（调试用）。
# 每次构建重写该行并带上注释，保证部署人员能直接看懂。
# --bundle 分支只有 .env，但同样要写这两项（--embed 尤其不能漏 SCAN_CACHEABLE=true）。
ENV_TMP="$DIST/.env.tmp"
awk '!/^SERVER_DAEMONIZE=/ && !/^# SERVER_DAEMONIZE:/ && !/^SCAN_CACHEABLE=/' "$DIST/.env" > "$ENV_TMP"
printf '\n# SERVER_DAEMONIZE: true=后台守护（./start.sh 立即返回）；false=前台（Ctrl+C 停止）\nSERVER_DAEMONIZE=true\n' >> "$ENV_TMP"
# AOT 类的注解无法在运行时通过反射读取（internal class 没有源文件/attributes），
# 必须直接反序列化构建期扫描结果，否则 #[ParamFormat]、#[Cacheable] 等 AOP 注解全部失效。
printf '\n# SCAN_CACHEABLE: AOT 产物必须为 true（依赖随包分发的 runtime/container/scan.cache 里的注解元数据）\nSCAN_CACHEABLE=true\n' >> "$ENV_TMP"
mv "$ENV_TMP" "$DIST/.env"

# TypePHP 嵌入式运行时依赖的共享库（换机器部署必须带上；跟随上面探测到的工具链版本）
# 全静态模式下二进制已自包含，跳过（省 ~100M 包体）
if [ "$FULL_STATIC" != "true" ]; then
    mkdir -p "$DIST/typephp-lib"
    cp "$PHP_HOME/lib/libphp.so" "$PHPX_HOME/lib/libphpx.so" "$DIST/typephp-lib/"
fi

# Hyperf Scanner 兼容补丁：AOT 类是 internal class，getFileName() 返回 false，
# 原版 Scanner.php:110 直接 lastModified(false) 抛 TypeError。仅修补分发副本，不动开发树。
if [ "$EMBED" != "true" ]; then
echo '==> 应用 Hyperf Scanner 兼容补丁（仅限 dist 副本）'
python3 - << 'PYEOF'
p = 'build/dist/vendor/hyperf/di/src/Annotation/Scanner.php'
s = open(p, encoding='utf-8').read()
old = """        foreach ($classes as $className => $reflectionClass) {
            $reflectionClassMap[$className] = $reflectionClass->getFileName();
            if ($this->filesystem->lastModified($reflectionClass->getFileName()) >= $lastCacheModified) {"""
new = """        // TypePHP AOT 补丁②：AOT 类在磁盘上没有源文件，Finder 扫描不到，
        // 注解（#[Cacheable] 等）无法收集；这里把预声明的 internal 类直接补充进扫描集
        foreach (get_declared_classes() as $aotClass) {
            if (! isset($classes[$aotClass])) {
                try {
                    $aotRef = new \\ReflectionClass($aotClass);
                    if ($aotRef->isInternal() && $aotRef->getFileName() === false) {
                        $classes[$aotClass] = $aotRef;
                    }
                } catch (\\Throwable $e) {
                }
            }
        }

        foreach ($classes as $className => $reflectionClass) {
            $refFileName = $reflectionClass->getFileName();
            if ($fileNameIsFalse = ($refFileName === false)) {
                // TypePHP AOT 类是 internal class，getFileName() 返回 false，跳过缓存比对直接收集注解
                $refFileName = '';
            }
            $reflectionClassMap[$className] = $refFileName;
            if ($fileNameIsFalse || $this->filesystem->lastModified($refFileName) >= $lastCacheModified) {"""
if old in s:
    open(p, 'w', encoding='utf-8').write(s.replace(old, new))
    print('patched:', p)
else:
    print('SKIP（已修补过或上游已变更）:', p)

# 补丁③：AOT 类已预声明为 internal class，无法生成代理也无源文件可读，ProxyManager 直接跳过
p3 = 'build/dist/vendor/hyperf/di/src/Aop/ProxyManager.php'
s3 = open(p3, encoding='utf-8').read()
old3 = """        $ast = new Ast();
        foreach ($proxies as $className => $aspects) {
            $proxyFiles[$className] = $this->putProxyFile($ast, $className);
        }"""
new3 = """        $ast = new Ast();
        foreach ($proxies as $className => $aspects) {
            // TypePHP AOT 补丁：AOT 类已预声明为 internal class，无源文件也无法被代理，跳过
            try {
                if ((new \\ReflectionClass($className))->isInternal()) {
                    continue;
                }
            } catch (\\Throwable $e) {
            }
            $proxyFiles[$className] = $this->putProxyFile($ast, $className);
        }"""
if old3 in s3:
    open(p3, 'w', encoding='utf-8').write(s3.replace(old3, new3))
    print('patched:', p3)
else:
    print('SKIP（已修补过或上游已变更）:', p3)
PYEOF
fi

# 内嵌 php.ini：swoole.use_shortname 是 PHP_INI_SYSTEM，只能启动前通过 ini 生效。
# 动态版工具链 swoole 6.2.0 默认 Off 无感；全静态 SDK 里的 swoole 6.2.2 默认 On，
# Hyperf StartServer 检查不通过会拒绝启动。嵌入式运行时启动时按 PHPRC 读 ini。
cat > "$DIST/php.ini" << 'EOF'
swoole.use_shortname = Off
EOF

# 启动脚本：PHPRC 指向 dist 目录读上面的 php.ini；动态版另设 LD_LIBRARY_PATH。
# 子命令：start（已在跑则保持）/ stop / restart（默认）/ status；pid 文件缺失但端口被占
# （如 dist 被重建删掉 pid 文件）→ 按端口找旧实例 master 停掉后再起；否则直接启动。
# 后台运行靠 Swoole 自带 daemonize（dist 的 .env 已置 SERVER_DAEMONIZE=true），不用 nohup。
# --bundle 单文件包同样生成该脚本：只读资源在首次启动时物化，其余行为一致。
cat > "$DIST/start.sh" << 'EOF'
#!/usr/bin/env bash
cd "$(dirname "$0")" || exit 1
export PHPRC="$PWD"
export LD_LIBRARY_PATH="$PWD/typephp-lib:${LD_LIBRARY_PATH:-}"
mkdir -p runtime/logs

# stdout.log 是 shell 重定向的裸文件，不会自动轮转。只在「确认没有实例在写」的
# 守护启动路径调用：stop/status/已在运行 时若 mv，运行中的进程 fd 会继续写 .1，反而失去轮转意义。
rotate_stdout_log() {
  local log=runtime/logs/stdout.log
  local max_mb=${STDOUT_LOG_MAX_MB:-128}
  [ -f "$log" ] || return 0
  local size
  size=$(stat -c%s "$log" 2>/dev/null || echo 0)
  if [ "$size" -gt $((max_mb * 1024 * 1024)) ]; then
    mv -f "$log" "$log.1" 2>/dev/null || true
    echo "stdout.log 超过 ${max_mb}MB，已滚动为 stdout.log.1"
  fi
}

PID_FILE=runtime/hyperf.pid
APP=__APP_NAME__
SELF="$PWD/$APP"

usage() {
  cat <<'USAGE'
用法: ./start.sh [start|stop|restart|status]

  start    启动（已在运行则保持不动）
  stop     停止
  restart  先停再启动（无参数时默认）
  status   查看状态（退出码 0=运行中，3=未运行）
USAGE
}

# pid 文件可能来自 dist 整体拷贝：必须确认该 pid 的可执行文件就是当前目录的二进制，
# 否则会把另一个目录里正在运行的同名实例杀掉（并行测试/灰度部署常见）。
pid_is_self() {
  [ -n "$1" ] || return 1
  [ "$(readlink -f "/proc/$1/exe" 2>/dev/null)" = "$(readlink -f "$SELF" 2>/dev/null)" ]
}

running_pid() {
  local pid
  [ -f "$PID_FILE" ] || return 1
  pid=$(cat "$PID_FILE" 2>/dev/null)
  kill -0 "$pid" 2>/dev/null && pid_is_self "$pid" || return 1
  echo "$pid"
}

service_port() {
  local port
  port=$(sed -n 's/^HTTP_PORT=//p' .env 2>/dev/null | tail -1)
  echo "${port:-9501}"
}

# pid 文件缺失（如 dist 被整体重建删掉）时按端口兜底找旧实例。
# master/manager/worker 都监听同一端口，master 的特征是：它的父进程不在这个
# 端口占用者集合里（worker 的父进程是 manager/master，在集合内）。
# 不能用 PPID=1 判断——WSL/容器里孤儿进程会被 reparent 到 subreaper（非 1）。
# 只认 comm 为二进制名且 exe 指向当前目录的进程，防止误杀占用端口的无关程序。
port_orphan_pid() {
  local port pids p ppid_of
  port=$(service_port)
  # 只接受纯数字行：精简镜像（如 alpine）的 lsof 不支持 -i 过滤时会输出全量 fd 表，不过滤会误判端口被占
  pids=$(lsof -ti:"$port" 2>/dev/null | grep -xE '[0-9]+')
  [ -n "$pids" ] || return 1
  for p in $pids; do
    ppid_of=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    if ! echo "$pids" | grep -qx "$ppid_of"; then
      if [ "$(ps -o comm= -p "$p" 2>/dev/null)" = "$APP" ] && pid_is_self "$p"; then
        echo "$p"
        return 0
      fi
      return 1
    fi
  done
  return 1
}

stop_pid() {
  local pid=$1 i
  kill "$pid" 2>/dev/null
  for i in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.5
  done
  echo "优雅停止超时，强制结束 $pid"
  kill -9 "$pid" 2>/dev/null
  sleep 1
  return 0
}

# 停止当前目录的实例（pid 文件优先，端口兜底）；未运行返回 1。
stop_service() {
  local pid
  if pid=$(running_pid); then
    echo "停止服务（pid $pid）..."
    stop_pid "$pid"
    rm -f "$PID_FILE"
    return 0
  fi
  if [ -f "$PID_FILE" ]; then
    echo "pid 文件指向已退出的进程，清理"
    rm -f "$PID_FILE"
  fi
  if pid=$(port_orphan_pid); then
    echo "端口 $(service_port) 被旧实例占用（pid $pid，pid 文件缺失），先停止..."
    stop_pid "$pid"
    return 0
  fi
  return 1
}

start_service() {
  local pid orphan port pids
  if pid=$(running_pid); then
    echo "已在运行（pid $pid）"
    return 0
  fi
  rm -f "$PID_FILE"
  if orphan=$(port_orphan_pid); then
    echo "端口 $(service_port) 被旧实例占用（pid $orphan，pid 文件缺失），先停止..."
    stop_pid "$orphan"
  else
    port=$(service_port)
    pids=$(lsof -ti:"$port" 2>/dev/null | grep -xE '[0-9]+')
    if [ -n "$pids" ]; then
      echo "端口 $port 被其他程序占用（pid $(echo $pids | tr ' ' ',')），请改端口或手动处理" >&2
      return 1
    fi
  fi

  # 按 .env 的 SERVER_DAEMONIZE 决定启动方式：
  # - true（守护）：stdout/stderr 必须在启动前由 shell 重定向到文件——PHP 层 StdoutLogger
  #   的流在进程启动早期就绑定启动终端的 fd 副本，Swoole daemonize 只重定向 fd 1/2
  #   影响不到它；不重定向则守护模式下日志照样打到启动终端，终端关闭后还可能写失败。
  # - false（前台）：直接输出到终端，Ctrl+C 停止（exec 让信号直达服务进程）。
  # 只有字面量 true 才后台，其余值（false/1/on/拼写错误/缺省）一律前台：默认不脱离终端更安全。
  # 显式 export 保证 Hyperf env() 与脚本判断一致（进程环境变量优先于 .env）。
  local daemonize
  daemonize=$(sed -n 's/^SERVER_DAEMONIZE=//p' .env 2>/dev/null | tail -1)
  if [ "$daemonize" = "true" ]; then
    export SERVER_DAEMONIZE=true
    rotate_stdout_log
    ./$APP start >> runtime/logs/stdout.log 2>&1
    sleep 1
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
      echo "已启动（pid $(cat "$PID_FILE")），日志：runtime/logs/"
      return 0
    fi
    echo "启动失败"
    return 1
  fi
  if [ -n "$daemonize" ] && [ "$daemonize" != "false" ]; then
    echo "SERVER_DAEMONIZE=$daemonize 不是 true/false，按前台处理"
  fi
  export SERVER_DAEMONIZE=false
  echo "前台模式运行（Ctrl+C 停止）"
  exec ./$APP start
}

status_service() {
  local pid port daemonize
  port=$(service_port)
  daemonize=$(sed -n 's/^SERVER_DAEMONIZE=//p' .env 2>/dev/null | tail -1)
  if pid=$(running_pid); then
    echo "运行中（pid $pid，端口 $port，配置 SERVER_DAEMONIZE=${daemonize:-未设置}）"
    return 0
  fi
  echo "未运行（端口 $port，配置 SERVER_DAEMONIZE=${daemonize:-未设置}）"
  return 3
}

ACTION="${1:-restart}"
case "$ACTION" in
  start) start_service ;;
  stop)
    if ! stop_service; then echo "未运行"; fi
    ;;
  restart)
    if stop_service; then :; fi
    start_service
    ;;
  status) status_service ;;
  -h|--help|help) usage ;;
  *)
    echo "未知参数：$ACTION" >&2
    usage >&2
    exit 2
    ;;
esac
exit $?
EOF
sed -i "s/__APP_NAME__/$APP_NAME/g" "$DIST/start.sh"
chmod +x "$DIST/start.sh"

# 清理编译中间产物：二进制已复制进 dist，build/typephp 是生成的 C++/目标文件缓存。
# --embed 模式保留 cache/（vendor opcode 缓存，重建一次要几分钟到十几分钟）；
# 其余生成物照常删除，下次编译仍为全量。
if [ "$EMBED" = "true" ]; then
    find build/typephp -mindepth 1 -maxdepth 1 ! -name cache -exec rm -rf {} + 2>/dev/null || true
else
    rm -rf build/typephp
fi
rm -rf "build/$APP_NAME" "build/$APP_NAME.rsp"

ELAPSED=$(( $(date +%s) - START_TS ))
echo "==> 完成：$DIST/ （$(du -sh "$DIST" | cut -f1)），耗时 $((ELAPSED / 60))m$((ELAPSED % 60))s"
if [ "$BUNDLE" = "true" ]; then
    echo "    分发产物：$DIST（二进制 + .env + php.ini + start.sh）"
    echo "    运行：cd $DIST && ./start.sh（首启自动物化 config/public/scan.cache；也可直跑 ./$APP_NAME start）"
else
    echo '    分发后运行：./start.sh'
    echo '    当前目录直接试运行：./build/dist/start.sh'
fi
