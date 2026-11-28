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
#   除 --no-full-static 外，所有参数原样透传给 tpc.php
#
# 前置依赖：
#   - php cli（Zend，用于引导 Hyperf 生成代理类）+ 项目 .env 可用
#   - TypePHP 工具链：按当前 php 版本自动选用 ~/.typephp/{php{ver},phpx{ver},bin/g++}；
#     编译器默认取 PATH 中的 tpc 命令（官方发布包），源码安装则用 TPC_BIN 指向
#     swoole-typephp/bin/tpc.php。以上任意一项可用 PHP_BIN/PHP_HOME/PHPX_HOME/PHPX_CC/TPC_BIN
#     环境变量覆盖
#   - python3（给 dist 副本打 Hyperf 兼容补丁）
#   - 全静态模式额外需要：clang（宿主）+ SDK 位于 ~/.typephp/phpx{ver}/full-static/sdk
#     （SDK 构建/获取见 typephp-hyperf-notes.md「全静态编译」一节）
#
# 执行流程（每步出错即中止）：
#   1. php bin/hyperf.php list  生成 Hyperf 代理类（runtime/container/proxy/）
#   2. 扫描 app/core 下含 #[Inject] 的类，原地重写 typephp.yml 的
#      # __PROXY_SOURCES_BEGIN/END__ 与 # __PROXY_IGNORE_BEGIN/END__ 标记区
#      （代理进 sources 参与编译、原类进 ignore 防同名冲突；标记区外手写内容不动，
#        幂等，可反复执行）
#   3. tpc.php 全量编译 → build/$APP_NAME（每次全量，无增量缓存）
#   4. 组装 build/dist/：二进制 + ignore 清单文件（Zend 运行时加载）+ vendor
#      （已编译的类/接口剔除、trait 保留）+ .env + 运行时共享库 + start.sh，
#      并对 dist 副本打 Scanner/ProxyManager 两个 AOT 兼容补丁（不动开发树）
#   5. 清理编译中间产物（build/typephp、build/$APP_NAME、*.rsp）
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
# 二进制名：必须与 typephp.yml 的 output 一致（可用环境变量覆盖）
APP_NAME="${APP_NAME:-my_app}"
# 默认全静态编译（--full-static）：二进制内含 PHP 内核（musl 静态链接），
# 零依赖分发、不再随包复制 typephp-lib。传 --no-full-static 退回动态链接模式
# （需随包带 typephp-lib 的 libphp.so/libphpx.so，目标机有 glibc 版本要求）。
# 其余参数原样透传给 tpc.php（-O 0-3 / --lto / --debug / --profile 等）；不传时默认 -O2
FULL_STATIC=true
ARGS=()
for a in "$@"; do
    if [ "$a" = "--no-full-static" ]; then FULL_STATIC=false; else ARGS+=("$a"); fi
done
[ ${#ARGS[@]} -eq 0 ] && ARGS=(-O2)
if [ "$FULL_STATIC" = "true" ]; then OPT=(--full-static "${ARGS[@]}"); else OPT=("${ARGS[@]}"); fi

# ── TypePHP 工具链定位（跟随当前 php 版本，逻辑同 .zshrc 的 typephp()）────
# 从 php 取版本号（如 84/85），自动选用 ~/.typephp 下对应版本的工具链；
# 换 php 版本（changephp）后无需改脚本。任意路径可用同名环境变量覆盖。
PHP_BIN="${PHP_BIN:-php}"
TYPEPHP_HOME="${TYPEPHP_HOME:-$HOME/.typephp}"
PHP_VER=$("$PHP_BIN" -r 'echo PHP_MAJOR_VERSION . PHP_MINOR_VERSION;')
export PHP_HOME="${PHP_HOME:-$TYPEPHP_HOME/php$PHP_VER}"
export PHPX_HOME="${PHPX_HOME:-$TYPEPHP_HOME/phpx$PHP_VER}"
export PHPX_CC="${PHPX_CC:-$TYPEPHP_HOME/bin/g++}"
TPC_BIN="${TPC_BIN:-tpc}"
for p in "$PHP_HOME" "$PHPX_HOME" "$PHPX_CC"; do
    [ -e "$p" ] || { echo "错误：TypePHP 工具链缺失：$p（当前 php $PHP_VER，可用 PHP_HOME/PHPX_HOME/PHPX_CC/TPC_BIN 覆盖）" >&2; exit 1; }
done
if [[ "$TPC_BIN" == */* ]]; then
    [ -e "$TPC_BIN" ] || { echo "错误：编译器不存在：$TPC_BIN" >&2; exit 1; }
else
    command -v "$TPC_BIN" >/dev/null || { echo "错误：PATH 中找不到 $TPC_BIN（或用 TPC_BIN 指定 tpc.php 路径）" >&2; exit 1; }
fi
echo "==> 工具链：php $PHP_VER，PHP_HOME=$PHP_HOME"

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

echo '==> 编译 TypePHP 二进制'
"$TPC_BIN" "$YML" "${OPT[@]}"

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

# 只复制生成清单中 ignore 的文件（这些由 Zend 运行时加载，必须随包分发）；
# 已编译进二进制的源码不再复制——ignore 问题全部解决后这里将只剩 vendor
echo '==> 复制 ignore 清单内的文件（保持目录结构）'
awk '/^ignore:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^  - \.\//{sub(/^  - \.\//,""); print}' "$YML" \
  | while read -r f; do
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
# 点选验证码的底图与中文字体（ClickCaptcha 已改用 BASE_PATH 定位，路径保持 app/Util/Captcha/ 结构）
mkdir -p "$DIST/app/Util/Captcha"
cp -r app/Util/Captcha/font app/Util/Captcha/image "$DIST/app/Util/Captcha/"

# vendor 默认整个运行时加载；sources 里显式拉入编译的 vendor 文件/目录中，
# 类/接口编译后已预声明为 internal class，可从 dist 副本剔除；
# 但 trait 只在编译期组合、运行时不注册（官方文档明确），Zend 加载的类 use 时仍需源文件——保留不删
cp -r vendor "$DIST/"
# public 只带静态资源（downloads/images 等）：attachment 是运行期上传目录
# （file.php 的 local root），开发机里是真实测试文件，必须排除，避免体积膨胀和数据泄漏。
mkdir -p "$DIST/public/attachment"
tar -C public --exclude=attachment -cf - . | tar -C "$DIST/public" -xf -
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
cp .env composer.json composer.lock "$DIST/"
# dist 默认守护模式运行（Swoole 自带 daemonize，无需 nohup）；改端口编辑 dist/.env 的 HTTP_PORT。
# SERVER_DAEMONIZE 同时被 start.sh 和 config/autoload/server.php 读取：
#   true  = 后台守护，./start.sh 启动后立即返回；
#   false = 前台运行，Ctrl+C 停止（调试用）。
# 每次构建重写该行并带上注释，保证部署人员能直接看懂。
ENV_TMP="$DIST/.env.tmp"
awk '!/^SERVER_DAEMONIZE=/ && !/^# SERVER_DAEMONIZE:/ && !/^SCAN_CACHEABLE=/' "$DIST/.env" > "$ENV_TMP"
printf '\n# SERVER_DAEMONIZE: true=后台守护（./start.sh 立即返回）；false=前台（Ctrl+C 停止）\nSERVER_DAEMONIZE=true\n' >> "$ENV_TMP"
# AOT 类的注解无法在运行时通过反射读取（internal class 没有源文件/attributes），
# 必须直接反序列化构建期扫描结果，否则 #[ParamFormat]、#[Cacheable] 等 AOP 注解全部失效。
printf '\n# SCAN_CACHEABLE: AOT 产物必须为 true（依赖随包分发的 runtime/container/scan.cache 里的注解元数据）\nSCAN_CACHEABLE=true\n' >> "$ENV_TMP"
mv "$ENV_TMP" "$DIST/.env"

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

# TypePHP 嵌入式运行时依赖的共享库（换机器部署必须带上；跟随上面探测到的工具链版本）
# 全静态模式下二进制已自包含，跳过（省 ~100M 包体）
if [ "$FULL_STATIC" != "true" ]; then
    mkdir -p "$DIST/typephp-lib"
    cp "$PHP_HOME/lib/libphp.so" "$PHPX_HOME/lib/libphpx.so" "$DIST/typephp-lib/"
fi

# Hyperf Scanner 兼容补丁：AOT 类是 internal class，getFileName() 返回 false，
# 原版 Scanner.php:110 直接 lastModified(false) 抛 TypeError。仅修补分发副本，不动开发树。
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

# 内嵌 php.ini：swoole.use_shortname 是 PHP_INI_SYSTEM，只能启动前通过 ini 生效。
# 动态版工具链 swoole 6.2.0 默认 Off 无感；全静态 SDK 里的 swoole 6.2.2 默认 On，
# Hyperf StartServer 检查不通过会拒绝启动。嵌入式运行时启动时按 PHPRC 读 ini。
cat > "$DIST/php.ini" << 'EOF'
swoole.use_shortname = Off
EOF

# 启动脚本：PHPRC 指向 dist 目录读上面的 php.ini；动态版另设 LD_LIBRARY_PATH。
# 幂等启动：pid 文件存在且进程活着 → 先停再起（即重启）；pid 文件缺失但端口被占
# （如 dist 被重建删掉 pid 文件）→ 按端口找旧实例 master 停掉后再起；否则直接启动。
# 后台运行靠 Swoole 自带 daemonize（dist 的 .env 已置 SERVER_DAEMONIZE=true），不用 nohup。
cat > "$DIST/start.sh" << 'EOF'
#!/usr/bin/env bash
cd "$(dirname "$0")"
export PHPRC="$PWD"
export LD_LIBRARY_PATH="$PWD/typephp-lib:${LD_LIBRARY_PATH:-}"
mkdir -p runtime/logs

PID_FILE=runtime/hyperf.pid
if [ -f "$PID_FILE" ]; then
  OLD_PID=$(cat "$PID_FILE")
  if kill -0 "$OLD_PID" 2>/dev/null; then
    echo "已在运行（pid $OLD_PID），执行重启..."
    kill "$OLD_PID"
    for i in $(seq 1 20); do
      kill -0 "$OLD_PID" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$OLD_PID" 2>/dev/null; then
      echo "优雅停止超时，强制结束 $OLD_PID"
      kill -9 "$OLD_PID"; sleep 1
    fi
  fi
else
  # 兜底：pid 文件缺失（如 dist 被整体重建删掉）时按端口找旧实例。
  # master/manager/worker 都监听同一端口，master 的特征是：它的父进程不在这个
  # 端口占用者集合里（worker 的父进程是 manager/master，在集合内）。
  # 不能用 PPID=1 判断——WSL/容器里孤儿进程会被 reparent 到 subreaper（非 1）。
  # 只认 comm 为 __APP_NAME__ 的进程，防止误杀占用端口的无关程序。
  PORT=$(sed -n 's/^HTTP_PORT=//p' .env 2>/dev/null); PORT=${PORT:-9501}
  # 只接受纯数字行：精简镜像（如 alpine）的 lsof 不支持 -i 过滤时会输出全量 fd 表，不过滤会误判端口被占
  PIDS=$(lsof -ti:"$PORT" 2>/dev/null | grep -xE '[0-9]+')
  ORPHAN_PID=''
  for p in $PIDS; do
    PPID_OF=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    if ! echo "$PIDS" | grep -qx "$PPID_OF"; then
      [ "$(ps -o comm= -p "$p" 2>/dev/null)" = "__APP_NAME__" ] && ORPHAN_PID=$p
      break
    fi
  done
  if [ -n "$ORPHAN_PID" ]; then
    echo "端口 $PORT 被旧实例占用（pid $ORPHAN_PID，pid 文件缺失），先停止..."
    kill "$ORPHAN_PID"
    for i in $(seq 1 20); do
      kill -0 "$ORPHAN_PID" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$ORPHAN_PID" 2>/dev/null; then
      echo "优雅停止超时，强制结束 $ORPHAN_PID"
      kill -9 "$ORPHAN_PID"; sleep 1
    fi
  elif [ -n "$PIDS" ]; then
    echo "端口 $PORT 被其他程序占用（非 __APP_NAME__ 实例），请手动处理" >&2
    exit 1
  fi
fi

# 按 .env 的 SERVER_DAEMONIZE 决定启动方式（只读 dist/.env，不接受同名 shell 环境变量覆盖）：
# - true（守护）：stdout/stderr 必须在启动前由 shell 重定向到文件——PHP 层 StdoutLogger
#   的流在进程启动早期就绑定启动终端的 fd 副本，Swoole daemonize 只重定向 fd 1/2
#   影响不到它；不重定向则守护模式下日志照样打到启动终端，终端关闭后还可能写失败。
# - false（前台）：直接输出到终端，Ctrl+C 停止（exec 让信号直达服务进程）。
# 值只认字面量 true/false：写成 1 时本脚本按前台处理，而 Hyperf env() 会当成 true，二者会不一致。
DAEMONIZE=$(sed -n 's/^SERVER_DAEMONIZE=//p' .env 2>/dev/null); DAEMONIZE=${DAEMONIZE:-true}
if [ "$DAEMONIZE" != "true" ]; then
  echo "前台模式运行（Ctrl+C 停止）"
  exec ./__APP_NAME__ start
fi
./__APP_NAME__ start >> runtime/logs/stdout.log 2>&1
sleep 1
if [ -f "$PID_FILE" ] && kill -0 "$(cat $PID_FILE)" 2>/dev/null; then
  echo "已启动（pid $(cat $PID_FILE)），日志：runtime/logs/"
else
  echo "启动失败"
  exit 1
fi
EOF
sed -i "s/__APP_NAME__/$APP_NAME/g" "$DIST/start.sh"
chmod +x "$DIST/start.sh"

# 清理编译中间产物：二进制已复制进 dist，build/typephp 是生成的 C++/目标文件缓存，
# 编译完成即无用，连同链接响应文件一起删除（下次编译为全量重新编译）
rm -rf build/typephp "build/$APP_NAME" "build/$APP_NAME.rsp"

ELAPSED=$(( $(date +%s) - START_TS ))
echo "==> 完成：$DIST/ （$(du -sh "$DIST" | cut -f1)），耗时 $((ELAPSED / 60))m$((ELAPSED % 60))s"
echo '    分发后运行：./start.sh'
echo '    当前目录直接试运行：./build/dist/start.sh'
