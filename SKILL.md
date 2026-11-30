---
name: hyperf-typephp-aot
description: Hyperf 框架项目的 TypePHP（AOT 静态编译）适配规范与迁移手册。触发场景：Hyperf 项目接入 TypePHP/tpc 编译、编写需 AOT 兼容的 Hyperf/PHP 代码、配置 typephp.yml、排查 AOT 编译或运行报错、Hyperf 项目闭源分发打包。
---

# Hyperf + TypePHP AOT 适配规范

> 沉淀自 真实生产项目（Hyperf 3.2）全量编译实战（项目案例见 docs/case-study.md）。
> 环境基线：TypePHP ≥ v0.6.8、PHP ≥ 8.4、PHPX ≥ 2.6.11。**低于此版本先升级**——大量编译器 bug 已修复，旧版本适配成本高得多。
> 本仓库根目录附参考实现模板：`build-dist.sh`（编译+组包一键脚本）、`typephp.yml`。

## 零、环境与路径约定（跑脚本前先对齐）

脚本按固定布局查找工具链和产物，换机器时保持同样布局即可；所有路径都可用环境变量覆盖。

### `~/.typephp/` 目录结构

```
~/.typephp/
├── bin/g++                          # 编译包装器：-fpermissive + rpath，最终 exec /usr/bin/g++
├── lib/conf.d/
├── php{84,85}/
│   ├── bin/php -> /usr/bin/php8.x   # 目标版本 PHP CLI（软链）
│   ├── bin/php-config
│   └── lib/libphp.so -> /usr/lib/libphp8.x.so   # 宿主 PHP embed 库（软链，不是副本）
├── phpx{84,85}/
│   ├── include/                     # PHPX 头文件（缓存/头文件校验）
│   ├── lib/libphpx.so               # 动态运行时（glibc，仅动态模式）
│   ├── src/misc/                    # 运行时胶水源码，全静态也参与编译
│   ├── src/{core,std,typephp}/      # 重建 phpx 时用
│   ├── thirdparty/                  # mpdecimal / opcache
│   └── full-static/sdk/             # 全静态 SDK
│       ├── include/                 # PHP + PHPX + 第三方头文件
│       ├── lib/libphp.a             # musl 静态 PHP 内核（当前 8.4.27 ZTS）
│       ├── lib/libphpx.a            # musl 静态 PHPX
│       ├── lib/musl/crt*.o          # musl 启动文件
│       ├── manifest.json            # Runtime Layer 来源与版本
│       └── sdk-manifest.json        # SDK 自身版本
├── phpx{84,85}.bak-preXXXX/         # 历史备份（升级回滚用）
└── var/build/
```

### 全静态编译实际读哪些

| 子目录 | 大小 | 全静态是否读取 |
|---|---|---|
| `full-static/sdk/` | ≈355M | ✅ 头文件 + `libphp.a` + `libphpx.a` + musl 启动文件 |
| `src/misc/` | ≈72K | ✅ 运行时胶水源码，直接参与编译 |
| `include/` | ≈352K | ✅ 缓存/头文件校验 |
| `lib/`、`thirdparty/`、`src/{core,std,typephp}` | ≈4M | ❌ 动态模式或重建 phpx 才用 |
| `full-static/sdk.bak-pre*` | ≈350M | ❌ 旧 SDK 备份，确认新版可用后可删 |

即：`phpx{84,85}` 约 800M 里，全静态真正用到的约 356M，另外约 350M 是上一版 SDK 备份。

### 编译器与项目产物

| 路径 | 用途 |
|---|---|
| `tpc`（PATH）或 `$TYPEPHP_SRC/bin/tpc.php`（约定布局：`$TYPEPHP_HOME/swoole-typephp`） | 编译器入口；官方发布包用 PATH 里的 `tpc`，源码安装放约定目录，或用 `TPC_BIN`/`TYPEPHP_SRC` 指定 |
| `$TYPEPHP_SRC/build/` | 工具链持久构建区：`dist/` 归档、`logs/`、Runtime Layer 与 SDK 中间目录；**不要放 `/tmp`** |
| `<项目>/build/typephp/` | 编译中间产物；`--embed` 只保留 `cache/`（opcode 缓存，可整目录删，删后下次全量重建慢） |
| `<项目>/build/$APP_NAME` | 编译出的二进制，名字必须与 `typephp.yml` 的 `output` 一致 |
| `<项目>/build/dist/` | 最终分发目录（整个拷走即可运行） |

- **版本选择**：跟随 PATH 中的 `php`（取其 major.minor），切换 PHP 版本（`changephp` / `update-alternatives` / `phpenv`）后直接执行即可，无需改脚本。
- **模板位置**：`build-dist.sh` 与 `typephp.yml` 放在项目根目录（与 `composer.json` 同级）。
- **`build/` 正常只有两项**：`dist/` + `typephp/cache/`。日志、旧缓存备份（`typephp-cache.bak/`）等均为人工产物，可随时删；`cache/` 删了只影响下次编译耗时，不影响产物。

### 能不能直接拷到别的 Linux 服务器？

| 拷什么 | 能否直接用 | 说明 |
|---|---|---|
| `phpx{ver}/full-static/sdk/` | 可以（linux-x64） | 纯头文件 + musl 静态库 + 启动文件，不依赖目标机 glibc；但仍需目标机有 clang 和完整 TypePHP 工具链才能编译 |
| 整个 `~/.typephp/` | 仅同发行版/同 ABI 可试 | `php{ver}/lib/libphp.so` 是指向宿主 `/usr/lib/libphp8.x.so` 的软链；`libphpx.so` 依赖宿主 glibc/gmp/mpfr/libstdc++。换发行版或大版本应重建 |
| 全静态编译产物 `build/dist/` | 可以（linux-x64） | 单二进制 `statically linked`，目标机不需要 PHP、不挑 glibc/musl；必须整个 `dist/` 一起拷（vendor/config/public/.env/php.ini/start.sh） |

`php{ver}/lib/libphp.so` 是系统包 `libphp8.x-embed` 的软链，不是 TypePHP 的编译产物；拷软链无效，
拷实体 `.so` 仍受宿主 glibc/依赖库/ABI 限制。全静态编译不读它（用 SDK 的 `libphp.a`），只有动态编译才需要。

全静态产物的边界：架构必须是 x86_64（当前 SDK 为 `linux-x64`）；PHP 内核版本由 SDK 决定（当前 8.4.27）；
`file` 应显示 `statically linked`、`ldd` 应为 `not a dynamic executable`；最终以空 alpine 容器挂载 `dist/` 实跑为准。
`--no-full-static` 的动态产物不适用，它依赖目标机 glibc 和 `typephp-lib`。

### `typephp` 统一入口（落成 `~/.local/bin/typephp`）

工具链按约定的布局放好后，把入口落成 PATH 里的可执行文件——交互式 shell、CI、
`build-dist.sh` 共用同一份。**约定布局**：

```
$TYPEPHP_HOME/                 # 默认 ~/.typephp
├── php{ver}/                  # PHP 前缀（含 bin/php、lib/libphp.so 等）
├── phpx{ver}/                 # PHPX 前缀（含 full-static/sdk）
├── bin/g++                    # 编译器包装器
└── swoole-typephp/            # 编译器源码（含 bin/tpc.php）
```

遵循这个布局就**零参数直接用**；不遵循也没关系，下文所有路径都是变量，用环境变量传自己的
目录，或直接用 `TPC_BIN` 指向任意编译器，脚本本身不用改。源码仓库放在别处时，软链
`ln -s /path/to/swoole-typephp $TYPEPHP_HOME/swoole-typephp` 也算遵循布局。

```bash
mkdir -p ~/.local/bin
cat > ~/.local/bin/typephp <<'EOF'
#!/usr/bin/env zsh
# 统一入口：跟随当前 php 版本自动选用工具链；所有路径均可用环境变量覆盖。
set -e
: "${TYPEPHP_HOME:=$HOME/.typephp}"                 # 工具链根目录（约定布局）
: "${TYPEPHP_SRC:=$TYPEPHP_HOME/swoole-typephp}"     # 编译器源码目录（含 bin/tpc.php）
ver=$(php -r 'echo PHP_MAJOR_VERSION . PHP_MINOR_VERSION;' 2>/dev/null)
[[ -d "$TYPEPHP_HOME/php$ver" ]] || {
  echo "typephp: $TYPEPHP_HOME/php$ver 未搭建（用 TYPEPHP_HOME 覆盖）" >&2; exit 1; }
export PHP_HOME="${PHP_HOME:-$TYPEPHP_HOME/php$ver}"
export PHPX_HOME="${PHPX_HOME:-$TYPEPHP_HOME/phpx$ver}"
export PHPX_CC="${PHPX_CC:-$TYPEPHP_HOME/bin/g++}"
exec "${TPC_BIN:-$TYPEPHP_SRC/bin/tpc.php}" "$@"
EOF
chmod +x ~/.local/bin/typephp
```

原理：`php -r` 取当前 PATH 里 php 的 major.minor（84/85…）→ 按 `TYPEPHP_HOME` 拼出
`PHP_HOME/PHPX_HOME/PHPX_CC` → 带这三个变量执行 `TPC_BIN` 或 `$TYPEPHP_SRC/bin/tpc.php`
（默认 `$TYPEPHP_HOME/swoole-typephp`），参数原样透传。换 PHP 版本（`changephp`）后无需改
任何东西；自己编译的 PHP / PHPX 放进 `$TYPEPHP_HOME/php{ver}`、`phpx{ver}` 即可。

落成命令后**不必**再在 `~/.zshrc` 定义同名函数：命令位于 PATH，非交互脚本同样可见。
之后 `./build-dist.sh --bundle` 零参数即可，输出会显示 `使用 PATH 中的 typephp 封装`。
（若你仍保留同名 shell 函数，函数优先于 PATH 命令，两者逻辑一致即可，不要各自硬编码路径。）

#### 可覆盖的环境变量（全部可选）

| 变量 | 默认 | 作用 |
|---|---|---|
| `TYPEPHP_HOME` | `~/.typephp` | 工具链根目录（其下 `php{ver}`、`phpx{ver}`、`bin/g++`） |
| `TYPEPHP_SRC` | `$TYPEPHP_HOME/swoole-typephp` | 编译器源码目录（`bin/tpc.php`、`src/Build/*`）；不在此布局就传自己的路径 |
| `PHP_BIN` | `php`（PATH 中） | 版本探测用的 php，可指向任意绝对路径 |
| `PHP_HOME` / `PHPX_HOME` / `PHPX_CC` | 由 `TYPEPHP_HOME` + 版本推导 | tpc 需要的 PHP 前缀 / PHPX 前缀 / 编译器包装器 |
| `TPC_BIN` | 自动探测 | 直接指定编译器（`tpc` 命令名或 `tpc.php` 路径），优先级最高 |
| `TPC_WRAPPER` | 空 | 指定封装脚本，等价 TPC_BIN 但优先级低于它 |
| `APP_NAME` | `typephp.yml` 的 `name` | 产物二进制名 |
| `BUNDLE_PUBLIC_PATHS` / `BUNDLE_EXTRA_PATHS` / `BUNDLE_EXCLUDE_PATHS` | 见脚本 | `--bundle` 资源清单（public 只读目录 / 额外资源 / 排除前缀） |

`build-dist.sh` 的编译器定位顺序：
`TPC_BIN` > `TPC_WRAPPER` > PATH 中 `typephp` > PATH 中 `tpc` > `$TYPEPHP_SRC/bin/tpc.php`；
工具链目录缺失时按 `TYPEPHP_HOME` 推导，全部可用上面的变量覆盖。

完全不用本仓库约定路径时，`tpc.php` 只认三个变量，等价写法：

```bash
PHP_HOME=/opt/php85 PHPX_HOME=/opt/phpx85 PHPX_CC=/opt/typephp-g++ \
php /path/to/swoole-typephp/bin/tpc.php project.yml
```

注意：shell 函数只对交互式 shell 生效（`[[ ]]` 需 zsh/bash），CI/非交互脚本不加载
`.zshrc`，所以统一入口请用 `~/.local/bin/typephp` 这类可执行文件。

## 一、代码红线（Zend 合法但 TypePHP 拒绝或语义不一致）

**规范定位（锁定）**：TypePHP 上游实现是唯一标准，本 skill 只负责「让 Hyperf 项目适配编译器并完成编译」，**不修改 typephp 源码、不维护本地补丁**；上游行为变化时升级工具链，再让项目代码跟进。项目开发必须满足本节红线，`build-dist.sh` 在编译前强制执行自动闸门（`./build-dist.sh --aot-check` 可单独跑），命中即阻断构建。

日常写 Hyperf 代码就按这些写；迁移旧项目时先逐条排查。**最准的扫描器是编译器本身**——先跑一次编译，按报错逐条处理，人工 grep 只做补充。

1. **变量类型不可变**：参数声明 `array` 后不能再赋对象。
   `$update = collect($update);` ❌ → 换新变量 `$rows = collect($update);` ✅
2. **实参个数必须等于形参个数**：Zend 静默忽略多余实参，TypePHP 直接报 `expects exactly N arguments, M given`。重点查「给无参方法传参」的调用点。
3. **switch 每个 case 必须显式终止**（return/break/continue/exit/throw），不允许落到底自然结束。
4. **父子类禁止同名属性（属性遮蔽），与可见性无关**（PHP 允许父 private + 子同名重新声明，TypePHP 一律拒绝）。vendor 继承链踩中（如 symfony `Command::private $name` vs Hyperf `Command::protected ?string $name`）则该链整链放弃编译，对应类进 ignore。
5. **避免 `func_get_args()/func_num_args()` 做参数探测**：typephp#43 只修了 C++ 编译失败（`10ecb944`），语义仍是「按声明参数槽位（含默认值）计数」，官方定性为有意设计；省略可选参数时返回 `[null]`/声明个数，不是 Zend 的实际传参。需要可变参数一律显式 `...$args`；Hyperf Model 的 `isDirty/isClean/wasChanged` 用 hyperf#7803/fork 的显式 `...$extra`，不要改回去。
6. **保留关键词方法**：`toInt/toFloat/toString/toBool/toArray` 只允许 `public`、非 static、无参数、返回类型精确匹配；带参数会直接报 `Conversion method ... must not accept arguments`（typephp#192 **官方 closed as not planned**，当前版本仍未放开）。需要参数就改名（`toText()/render()/describe()`）。`toAny/toRef/toObject/instanceOf/toStdList/toStdDict/toStream/toBigInt/toBigFloat/toDecimal` 普通类禁止声明。
7. **其它官方明确禁止**：`$$` 可变变量、`extract`、`Closure::bind/call/bindTo`、闭包/箭头函数按引用返回、`declare(strict_types=0)`、对未定义变量 isset、`$array[null]` 键（会被当 `$array[]` 追加）。
8. **自研框架按「文件是否存在」定位类的逻辑**（如魔术方法 `__get` 按约定类名找文件做隐式注入）：`file_exists` 必须改 `class_exists`——AOT 类无磁盘文件。
9. **引用参数方法（同时要跑 Zend 的项目）**：`Hyperf\Redis\Redis::scan(&$cursor, ...)` 这类扩展方法在 AOT 结果代码里直接传变量会报 `must be passed by reference, value given`。`toRef()` 只在 TypePHP 下有效（Zend 会 `Call to a member function toRef() on null/int`），所以**双跑项目不要用 `toRef()`**：把调用包进 `typephp.yml` ignore 的运行时文件（如 `app/Util/Functions.php::redisScanKeys()`），由 Zend 执行，编译代码只按值传参。

### 1.1 自动闸门（构建强制）

`build-dist.sh` 编译前扫描 `app/ core/ bin/ aot/`，命中以下任意一条直接失败（不进入编译）：

| 规则 | 原因 |
|---|---|
| `eval()` / `extract()` / `$$` 可变变量 / `Closure::bind/bindTo/call` | 官方明确禁止 |
| `func_get_args()` / `func_num_args()` | 官方语义按声明槽位计数，与 Zend 不一致；改显式 `...$args` |
| `toInt/toFloat/toString/toBool/toArray` 声明带参数 | 官方 not planned，带参数即编译失败；改名实现 |
| `->toRef()` | 仅 TypePHP 可用，双跑项目在 Zend 下必崩；抽到 ignore 的运行时函数 |
| `declare(strict_types=0)` | 官方禁止 |
| `$array[null]` | 会被当成 `$array[]` 追加，语义错误 |

个别行确需保留时，在**该行行尾**加 `// aot-ok` 并在 PR 里说明原因；整文件豁免不允许（避免闸门形同虚设）。

## 二、框架机制冲突与标准解法

### 2.1 `#[Inject]` 属性注入 → 代理接管机制（核心）

AOT 类是预声明的 internal class，Hyperf 运行时生成的代理文件永不被加载，`#[Inject]` 属性静默为 null。**不要**改业务代码，标准解法：

1. 编译前 `rm -rf runtime/container && php bin/hyperf.php list`（任意命令即可触发框架引导生成代理类，无需起服）
2. 扫描 `grep -rlE '^[[:space:]]*#\[Inject' app/ core/ --include='*.php'`（**必须锚定行首**，否则注释里的字样误匹配）
3. 含 `#[Inject]` 的类：其代理文件 `runtime/container/proxy/*.proxy.php` 进 typephp.yml sources 参与编译，原类进 ignore 防同名冲突；`vendor/hyperf/di/src/Aop/ProxyTrait.php` 和 `PropertyHandlerTrait.php` 常驻 sources（代理类 use 这两个 trait，编译期组合需要源码）
4. 代理接管的原类**不复制进 dist**（类已被代理版 AOT 预声明，autoload 永不触发）

模板脚本 `build-dist.sh` 已把第 2、3 步做成幂等的 yml 标记区原地重写（`# __PROXY_SOURCES_BEGIN/END__`、`# __PROXY_IGNORE_BEGIN/END__`），新增 `#[Inject]` 类零配置自动接管。

注意：
- **vendor 里的 `#[Inject]` 不在扫描范围**（如 Qbhy `AuthMiddleware`）→ fork 改掉（改构造函数经 ApplicationContext 解析）或整类 ignore
- 没有自身 `#[Inject]` 但父类有的类也会生成代理——该子类走直接编译桶即可，父类注入由父类代理构造函数的 `__handlePropertyHandler` 完成

### 2.1.1 `__DIR__` 编译期固化 → 运行期资源用 BASE_PATH

参与编译的代码里 `__DIR__`/`__FILE__` 在编译期被固化为**开发机绝对路径**，分发后指向不存在的位置（宿主机同目录有开发树时完全无感，空环境才暴露）。规则：

- 运行期资源（字体、图片、模板等）一律 `BASE_PATH . '/app/...'` 定位（入口 typephp_main 按 `/proc/self/exe` 真实位置定义 BASE_PATH）
- 非 PHP 资源不在 ignore 清单、不会自动进 dist——组包脚本必须显式复制（模板 build-dist.sh 有示例：Captcha 的 font/image）
- 验收手段：**空容器实测**（`docker run -v dist:/app alpine`），宿主机跑通不算数
- 代理构造函数由框架模板以 `parent::__construct(...func_get_args())` 转发，AOT 下会抛 `Cannot call func_get_args() dynamically`；代理构造函数没有声明参数、容器只传零个实参，构建脚本统一改写为 `parent::__construct()`。代理里的 `compact(['x'])` 同理会抛 `Cannot call compact() dynamically`，构建脚本展开成 `['x' => $x]`

### 2.2 注解扫描（Scanner）→ dist 副本补丁（3 个，只打分发副本不动开发树）

- 补丁①：AOT 类 `getFileName()` 返回 false，原版 `lastModified(false)` 抛 TypeError → 跳过缓存比对直接收集注解
- 补丁②：Finder 扫磁盘收集不到无文件的编译类（报 `listener xxx is not defined`）→ `get_declared_classes()` 把预声明 AOT 类补进扫描集
- 补丁③：ProxyManager 对 AOT 类跳过代理生成

**补丁②不足以救注解**：AOT 类是 internal class，`ReflectionClass::getAttributes()` 读不到源文件里的 attributes，`#[Cacheable]`/`#[ParamFormat]`/`#[Command]` 等注解仍然全部丢失。生产解法是走 Hyperf 自带的注解缓存：

- 构建期 `php bin/hyperf.php list` 生成的 `runtime/container/scan.cache` **随包分发**到 `dist/runtime/container/scan.cache`
- dist 的 `.env` 设 `SCAN_CACHEABLE=true`（`config/config.php` 的 `scan_cacheable` 读它），启动时直接反序列化注解收集器
- 缓存里的 [1] 代理文件映射、[2] 切面代理映射含构建机绝对路径，分发前清空（AOT 类启动即已声明，不会走 autoload）
- **`--bundle`/`--embed` 也必须做这两步**：scan.cache 在**嵌入前**清空 [1]/[2]，dist 的 `.env` 最后统一写 `SCAN_CACHEABLE=true`。漏掉的症状：启动走重扫路径（扫描集含 `vendor/hyperf/di/src`），trait 不在 AOT 类表 → `Class Hyperf\Di\Aop\PropertyHandlerTrait not exist`，且注解仍是残缺的。`build-dist.sh` 已处理（bundle 时临时改开发树缓存、编译后还原）
- **scan.cache 中带注解、启动时会被实例化的类必须存在于 dist**：`ignore` 清单文件全部随包复制，不能因为"生产用不到"省略（如带 `#[Command]` 的脚手架命令，缺文件会让启动报 `Class not found`）
- **不要把它当普通缓存删掉验证**：删后确实会自动重建，但 AOT 类 `getAttributes()` 为空，重建出来的是缺注解的残缺缓存；表现为 `#[ParamFormat]` 不校验、`#[Cacheable]` 不缓存、接口直接 500，而不是启动报错。源码（Zend）模式下才是"删了重扫即可"

补丁实现见模板 `build-dist.sh` 内嵌 python 段。

### 2.3 AOP 切面注解对 AOT 类不生效

`#[Cacheable]`、`#[ParamFormat]` 这类切面默认在编译类上**静默失效**（不报编译错误）：参数校验不执行、缓存不写、业务可能直接 500。必须两步同时做，缺一不可：

1. **切面代理参与编译**：`runtime/container/proxy/*.proxy.php` 中含 `__proxyCall` 的代理进 sources、原类进 ignore 防同名冲突。`build-dist.sh` 已自动扫描这类代理，与 `#[Inject]` 代理共用同一标记区，新增注解类零配置接管
2. **注解元数据进运行时**：按 2.2 节随包分发 `scan.cache` + `SCAN_CACHEABLE=true`

注意：`SCAN_CACHEABLE=true` 时运行期不会再生成代理（ProxyManager 不执行），所以第 1 步不可省；反之只编译代理、不带注解缓存，代理里 `handleAround` 匹配不到切面，仍然退化成直接执行原方法。

验收：
- 参数必填校验：带 `#[ParamFormat]` 的接口传 `{}` 应返回业务错误（如 `缺少参数:xxx`），不是 500
- 缓存切面：调用后 redis 出现 `c:方法名:*` 键

### 2.4 Model / 软删除

**官方已修复**（2026-09-03，master 提交 `d39bd7fd`「preserve dispatch for trait method overrides」+ `59ef0885`「preserve trait metadata for class_uses」，即 typephp#75/#76）。编译器含这两个提交后，`use SoftDeletes` 的 Model 直接写原版即可，软删除与全局作用域在 AOT 下均正常（已实测：删除走 `UPDATE deleted_at`、列表自动过滤软删记录）。

**仅当编译器版本旧于上述提交时**，才需要给 `use SoftDeletes` 的 Model 打下面这套兜底模板（`class_uses_recursive()` 对 AOT 类返回空 → `bootTraits` 漏调 `bootSoftDeletes`；trait 同名方法覆盖父类继承方法丢失 → `destroy()` 变物理删库）：

```php
use SoftDeletes {
    // trait 同名方法无法覆盖父类继承方法，起别名保底（typephp#75）
    performDeleteOnModel as protected softDeletePerformDeleteOnModel;
}

protected function bootTraits(): void
{
    parent::bootTraits();
    // AOT 下 class_uses_recursive 取不到 trait，显式补调（typephp#76）
    if (! in_array(SoftDeletes::class, \Hyperf\Support\class_uses_recursive(static::class), true)) {
        static::bootSoftDeletes();
    }
}

protected function performDeleteOnModel()
{
    $this->softDeletePerformDeleteOnModel();
}
```

### 2.5 hyperf/database 的 func_get_args

`Model::save()` 里 `isDirty()` 无参调用得 `[null]` → 恒 false → **编辑静默无效**。修复已合并 hyperf/hyperf master（PR hyperf/hyperf#7803，`isDirty/isClean/wasChanged` 改显式 `...$extra`）。**hyperf/database ≥ 3.2.4 只覆盖这三个方法**。

如果 `typephp.yml` 的 sources 还列了 Model 链其它文件，同款隐式接参有 13 处，必须一并 fork 适配（否则 `only('a','b')`、`addHidden('a','b')`、`destroy(1,2)` 这类多参写法在 AOT 下只剩第一个参数）：

| 文件 | 方法 |
|---|---|
| `Model` | `all` `with` `load` `loadMissing` `loadCount` `destroy` `fresh` |
| `HasAttributes` | `only` `syncOriginalAttributes` `append`（+ `isDirty/isClean/wasChanged`） |
| `HasEvents` | `addEvents` |
| `HidesAttributes` | `addHidden` `addVisible` |

改法固定：首参加 `...$extra`，把 `func_get_args()` 换成 `[$x, ...$extra]`，并保留原有 `is_array($x) ? $x : ...` 分支语义；可空首参（如 `addHidden($attributes = null)`）用 `is_null($x) && $extra === [] ? [] : [$x, ...$extra]`。

自检命令（编译源里应为 0 处）：

```bash
grep -rn 'func_get_args\|func_num_args' app core vendor/hyperf/database/src/Model
```

### 2.6 vendor 补丁的 fork / composer 规范

- fork 的默认分支（`master`）= 发布线，承载「上游基线 + 补丁」；在补丁 commit 上打**四段版本 tag**（如 `3.2.3.1`），一个 tag = 一次可复现快照，composer 只认 tag
- `composer.json` 用 `"type": "git"` + `https://github.com/<user>/<repo>.git`
  - 不用本地绝对路径：换机器/CI `composer install` 直接失败
  - 不用 `"type": "vcs"`：GitHub 会走 `api.github.com` 列 tag，受限网络下报 `curl error 92`
- 版本写 tag 本身，不用 `dev-分支 as x.y.z`：分支会漂移，别名是在伪造版本号
- tag 必须落在依赖约束范围内且为 stable：`~3.2.0` 要求 `>=3.2.0 <3.3.0`，四段 `3.2.3.1` 满足；不要用 `3.2.3-p1`（stability=patch，低于 stable，默认不匹配）
- 保持 `"minimum-stability": "stable"` + `"prefer-stable": true`，不要为 vendor 补丁放宽全局稳定性
- **禁止直接改 `vendor/`**：下一次 `composer update/install` 会覆盖。曾因 `#[Inject]` → 构造函数注入的补丁只存在于 vendor，重新 clone 后 AOT 下鉴权全部 500（`call method guard on null`）
- 升级流程：`git fetch upstream --tags` → `master` merge/rebase 新 tag（冲突只在补丁文件）→ 打新 tag 并 push → 改 `composer.json` → `composer update <pkg>` → 重新 AOT 编译并验证接口（不能只验证启动）

### 2.7 单文件分发（资源物化）

`--embed` 只解决 vendor/app/core；config/public/字体/scan.cache 仍在磁盘。要做“发布物一个二进制”，用资源物化：

- 构建脚本生成 `build/bundle/manifest.php`（`version` + `force`/`config` 两组相对路径），把它和 `config`、`public` 只读子目录、字体、`runtime/container/scan.cache`、`composer.json/lock` 一起列进 `embedded-files`
- 入口判断 `is_file(__DIR__ . '/../build/bundle/manifest.php')`：命中才物化，普通构建/`--embed` 构建行为不变（manifest 构建后删除，磁盘上不存在）
- 物化时**读用 `__DIR__`**（编译期固化 = 嵌入表 key），**写用运行期 BASE_PATH**；`force` 组版本变化时覆盖，`config` 组按 hash 判断是否被本地改过
- 幂等 + 自愈：`.bundle-version` 存 JSON `{"version": "...", "config": {"相对路径": "sha256"}}`（兼容旧版纯版本字符串）。后续启动**先按清单校验文件是否齐全**：版本不变且文件齐全才跳过复制；任一文件缺失自动从二进制补回，并提示“检测到运行资源缺失 N 个，正在恢复”。标记缺失但文件齐全时只补齐 hash，不覆盖任何文件
- 升级语义（关键）：版本变化时 `force` 全量覆盖；`config` 逐个比较——local hash 等于记录值（没改过）才覆盖，本地改过的**保留并打印清单**；旧版纯字符串标记没有 hash，升级时先把旧文件备份到 `.bundle-backup/<旧版本>/` 再覆盖（否则“配置只在首次物化”会导致新绑定/新配置永远不生效，本项目就踩过：`dependencies.php` 旧文件让 dump-completion 修复失效）
- 恢复/备份失败（目录不可写）会列出失败路径并退出 1，不抛底层缺文件异常
- 两个东西必须留在包外：`.env`（敏感配置）、`php.ini`（`swoole.use_shortname=Off` 是 `PHP_INI_SYSTEM`，必须启动前生效，缺它 Hyperf 拒绝启动）——所以“单文件”实际是「二进制 + .env + php.ini + start.sh」
- `scan.cache` 在 embed 模式下**不能运行时重建**（AOT 类无源文件，Scanner 无法重扫），只能随包或物化
- 验证：首启后 config/public/scan.cache 生成、二次启动不重复物化、改 config 后重启保留、非 bundle 构建回归

**本仓库已内置可直接套用的实现**：

- `build-dist.sh` 支持 `--bundle`，资源路径用环境变量覆盖（默认值只是示例）：
  - `BUNDLE_PUBLIC_PATHS`：`public` 下随包的只读子目录，默认 `public/downloads public/images`
  - `BUNDLE_EXTRA_PATHS`：额外运行时资源（字体/底图等），默认 `app/Util/Captcha`
  - `BUNDLE_EXCLUDE_PATHS`：明确排除的路径前缀，默认 `public/attachment`
- `templates/typephp_main.php`：复制到 `bin/typephp_main.php` 即可（含物化 + 普通/`--embed` 兼容分支）
- `typephp.yml` 已带 `# __BUNDLE_SOURCES_BEGIN__/END__` 标记区，构建脚本自动清理

套用步骤：① 复制 `build-dist.sh`、`templates/typephp_main.php` → `bin/typephp_main.php`、`typephp.yml`；② 按项目改三个 `BUNDLE_*` 变量；③ `./build-dist.sh --bundle`；④ 首启验证物化与接口。

### 2.8 Symfony Console `DumpCompletionCommand`（换机启动必踩）

- **现象**：编译产物在本机启动正常，换服务器/空容器启动直接 `Uncaught UnexpectedValueException: PHP Request Startup: Failed to open directory`，栈顶在 `symfony/console/Command/DumpCompletionCommand.php::getSupportedShells()`。
- **原因**：Symfony 7.4 `Application::getDefaultCommands()` 会 `new DumpCompletionCommand()`，其 `configure()` 立即 `new DirectoryIterator(__DIR__.'/../Resources/')`；embedded-files 里的 `__DIR__` 是构建机绝对路径，目标机没有该目录。本机测试正常只是因为构建机路径真实存在——典型的“本机过、换机挂”。
- **解法（应用层，不改 vendor）**：
  1. `App\Kernel\Application extends Symfony\Component\Console\Application`，覆写 `getDefaultCommands()`，只返回 `HelpCommand/ListCommand/CompleteCommand`（去掉 dump-completion，分发环境用不到）；
  2. `App\Kernel\ApplicationFactory extends Hyperf\Framework\ApplicationFactory`，照抄 `__invoke()` 逻辑但 `new App\Kernel\Application()`；
  3. `config/autoload/dependencies.php` 绑定 `Hyperf\Contract\ApplicationInterface::class => App\Kernel\ApplicationFactory::class`；
  4. 这两个类放进 `typephp.yml` 的 `ignore` 走 Zend 运行时（AOT 不允许编译“继承 vendor 运行期类”的类，硬塞 `sources` 会编译失败）。
- **验证**：`mv vendor/symfony/console/Resources{,.bak}` 模拟目标机路径缺失，再启动 dist，应能正常 `start` 且 `list` 不含 `dump-completion`；验证后恢复目录。
- **配套**：该修复依赖 `config/autoload/dependencies.php` 的绑定，所以 2.7 的 config 升级必须可靠；老部署升级后如果仍报同样的错，说明 config 还是旧的——删掉该文件（或整个 `config/`）重启让二进制恢复，或使用新版入口的 legacy 标记自动备份覆盖。

## 三、typephp.yml 组织规则

- **config/ 永远 ignore + 随包分发**：官方明确配置不支持编译，运行时 include 动态加载
- **composer `autoload.files` 的函数文件永远 ignore**（重复声明冲突）
- **vendor 继承链有计划拉进 sources**：AOT 类 extends/implements 的 vendor 符号，把对应 vendor 文件/目录加进 sources 闭合继承链；链上若含 `#[Inject]` 或属性遮蔽等不兼容语法则整链放弃
- **trait 文件必须随 dist 保留源文件**（即使已编译）：TypePHP 的 trait 只在编译期组合、运行时不注册，Zend 加载的类 `use` 时仍需源文件；已编译的普通类/接口文件则从 dist 剔除（二进制已预声明）
- 纯开发脚手架（代码生成命令等）编不编译都行，建议 ignore 且不进 dist

## 四、现有项目一次性迁移 Checklist

1. **升级工具链**到基线版本，按第零节布局放好（`~/.typephp`、`tpc`）；PHPX 若需自编译，用 `-DCMAKE_CXX_FLAGS=-fpermissive`（ondrej 源 PHP 8.4+ 的 php_hash.h 在 C++ 下 void*→char* 不兼容）
2. **先跑规范闸门** `./build-dist.sh --aot-check`，再直接跑一次编译（编译器报错是最准的扫描器），按报错逐条「改写法」或「进 ignore」
3. 按第一节红线人工补扫，重点：参数重赋值类型变化、给无参方法传参、switch 无 break
4. **配置代理接管**（2.1 节）：生成代理 → 扫描 `#[Inject]` → yml 标记区
5. **vendor 继承链**：业务类继承的 vendor 符号拉进 sources（Model 链：`vendor/hyperf/database/src/Model/` 等），踩雷整链放弃
   - 若 sources 编译了 `Hyperf\ExceptionHandler\ExceptionHandler`，PHP 8.4.27 运行时会在注册子类时校验父类方法签名；
     `handle()` 引用的 `Swow\Psr7\Message\ResponsePlusInterface` 必须先注册。可在 sources 最前面加一个最小 PSR-7 接口桩
     （定义 `Psr\Http\Message\MessageInterface/ResponseInterface/StreamInterface`、`Swow\Psr7\Message\MessagePlusInterface/ResponsePlusInterface`），
     否则启动报 `Swow\Psr7\Message\ResponsePlusInterface must be registered before Hyperf\ExceptionHandler\ExceptionHandler`。
6. **Model 层**：所有 `use SoftDeletes` 的 Model 打 2.4 节兜底模板；composer `autoload.files` 函数文件加 ignore
7. **组包**：参照模板 `build-dist.sh` 的组装段——二进制 + ignore 清单文件 + vendor（剔已编译类、留 trait）+ config + public + .env + typephp-lib（libphp.so/libphpx.so，**全静态模式跳过**）+ php.ini + start.sh，并打 2.2 节三个 dist 补丁
   - **全静态（--full-static，默认开）**：需宿主 clang + SDK 于 `~/.typephp/phpx{ver}/full-static/sdk`（swoole-cli 构建，musl 静态 libphp.a）；产物零依赖可任意分发。注意 swoole ≥6.2.2 的 `use_shortname` 默认变回 On（PHP_INI_SYSTEM），dist 必须带 `php.ini`（Off）且 start.sh `export PHPRC=$PWD`
8. **冒烟验证**（必做清单）：
   - 验证码读写 + 登录拿 JWT（可给登录接口加 `E2E_TEST=true` 环境变量跳过验证码便于 curl 测试）
   - 列表 / 新增 / **编辑（确认真正落库——func_get_args 曾致编辑静默无效）**
   - **软删除：必须查库看 `deleted_at` 字段**——「列表里没了」无法区分软删/物理删
   - 各鉴权接口带 token 访问
9. 换机器/换二进制部署时 `scan.cache` 必须与新二进制**配套更换**（构建期 Zend 扫描产物随包分发）；`classes.cache`/`aspects.cache`/`proxy/` 可删，框架会从 scan.cache 重建。**绝不能删 scan.cache 让它自己重建**——AOT 类反射不到注解，重建出来是缺注解的残缺缓存，AOP 静默失效（见 2.2 节）

## 五、组包分发与运维规则

- dist 必带：二进制、`typephp-lib/`（动态模式）、start.sh、config、public 静态资源、.env、composer.json/lock（Hyperf `Composer::getLockContent()` 启动时读 lock 的 extra）、`runtime/container/scan.cache`
- 普通包额外带 vendor；`--embed` 包 vendor/app/core 的 PHP 已在二进制里，不再复制，只保留 `config/`、验证码字体底图（GD 需要真实路径）、`public/`、`.env`、composer.json/lock、scan.cache（实测 64 个文件，367M）
- **public 下的运行期上传目录（如 `attachment/`）不随包**：只建空目录，上传文件是环境数据，带上会体积膨胀并泄漏开发/测试文件
- dist 不带：`runtime/` 下的日志/pid/proxy/classes.cache（框架运行时自建）、代理接管的原类、已编译源码
- **例外**：`runtime/container/scan.cache` 必须随包带上（AOT 类运行时反射不到注解，靠它还原 `AnnotationCollector`，见 2.2 节）；dist 里 `SCAN_CACHEABLE=true`
- dist 的 .env 强制 `SERVER_DAEMONIZE=true`；`--bundle` 与 `--embed` 都生成 `start.sh`：`./start.sh` 即后台守护、命令 0.x 秒返回；改 `false` 为前台调试（Ctrl+C 停止），重新构建会写回 `true`。`start.sh` 只认字面量 `true` 为后台，其余值（`1`/`on`/拼写错误/缺省）一律前台并显式 `export SERVER_DAEMONIZE=false`；`config/autoload/server.php` 必须用 `filter_var(..., FILTER_VALIDATE_BOOLEAN)` 严格解析，禁止 `(bool) env(...)`（`false` 拼错会变 true 静默后台化）。启动瞬间 Worker 日志可能仍打到终端（StdoutLogger 持启动终端 fd 副本），不代表前台。端口走 `HTTP_PORT`
- start.sh 要求：设 `LD_LIBRARY_PATH`；**启动前 shell 层把 stdout/stderr 重定向到 `runtime/logs/stdout.log`**（PHP 层 StdoutLogger 的流在启动早期绑定启动终端的 fd 副本，daemonize 的 fd 1/2 重定向影响不到它，不重定向则守护模式下日志仍打到启动终端、终端关闭后可能写失败）；子命令 `start`（已在跑则保持）/ `stop` / `restart`（无参数默认）/ `status`（0=运行中，3=未运行）；**pid 文件缺失但端口被占的兜底**——`lsof -ti:$PORT` 集合中父进程不在集合内的是 master（不能用 PPID=1 判断：WSL/容器孤儿进程被 reparent 到 subreaper），且只认 `comm` 为二进制名的进程防误杀
- 构建脚本 `rm -rf dist` 前先按旧 pid 停运行中的实例

### 5.1 `embedded-files`（单文件分发）现状

- 编译器侧已支持 `embedded-files`：把 vendor/资源原样归档，未 AOT 的 PHP 生成 OPcache opcode；运行时按**构建期绝对路径**查表（`__DIR__` 编译期常量正好命中），二进制可换目录运行。
- Hyperf 项目不能“所有文件一个二进制”：`config/autoload` 由 Symfony Finder 遍历目录、验证码底图/字体走 GD `realpath`、`public` 静态资源与 `.env`/上传目录必须真实可写，这些只能留在磁盘。可嵌入的是 `vendor` + 未编译的 `app/core`（保证 Composer classmap 的构建期路径能命中）；嵌入后 dist 不再复制 app/core 的 PHP，只留验证码字体/底图。
- **间接变量（typephp issue #200）已由官方修复**：`EmbeddedOpcodeGenerator` 旧实现把所有内置函数写进 `disable_functions`，OPcache 优化器因此无法把 `compact()/extract()/get_defined_vars()/func_get_args()` 标记为 `ZEND_FUNC_INDIRECT_VAR_ACCESS`，对应 CV 被当死变量消除；运行时 `compact()` 读到空符号表，报 `Undefined variable`（Hyperf 登录链路 `vendor/hyperf/database/src/Query/Builder.php:734` 必现）。
  - **官方结论（2026-11-30）**：PR 已关闭，由「原生 opcode 编译 + 缓存失效修复」统一解决（commit `e5fd0b38`，随后合入 master）。**本项目只走这一条路径：升级工具链，不维护任何本地补丁。**
  - 前置校验：`build-dist.sh --embed` 会检查工具链是否含 `src/Build/EmbeddedOpcodeCompiler.php`（官方修复的入口），缺失直接报错退出；非源码安装无法探测，由工具链版本保证。
  - embed SAPI 的 OPcache 是静态编入的：官方实现仍把 `zend_extension=opcache` 写进编译 INI，只会产生启动告警，且告警进 stdout 会触发 `Build PHP version changed`；同时 embed SAPI 默认把错误打到 stdout，官方“无法编译的 vendor 文件自动跳过”依赖 stderr。`build-dist.sh` 已在编译器专用 scan 目录放置 `display_startup_errors=0 + display_errors=stderr`，无需手工处理。
  - 验收：登录、`project/list`、以及 `compact()`/`func_get_args()` 路径（代理构造函数/模板转发）实测通过，确认 embedded-files 不再丢 CV。

### 5.2 stdout.log 异常风暴（生产必看）

守护模式下 `start.sh` 把 stdout/stderr 重定向到 `runtime/logs/stdout.log`，这是**裸文件**，进程运行时不会自己轮转。以下场景会在几分钟内写出 GB 级日志：

- `Hyperf\AsyncQueue\Driver\Driver::consume()` 的 `catch` 每轮循环把完整异常字符串（含堆栈）写 `StdoutLoggerInterface`。Redis/DNS 连接失败时一轮几十毫秒，`stdout.log` 会秒级暴涨。
- 定时任务/自定义进程在循环里直接写 stdout 堆栈。

标准防护（三层，缺一不可）：

1. **应用层限流**：把 `StdoutLoggerInterface` 绑定到限流装饰器（相同 `level + message` 窗口内只输出一次 + 单窗口总条数上限），参数进配置文件。**不要直接绑 `NullOutput` 静默**：async-queue 的异常只走 stdout，静默后故障完全不可见。
2. **启动层滚动**：`start.sh` 模板在启动前检查 `runtime/logs/stdout.log`，超过 `STDOUT_LOG_MAX_MB`（默认 128）就 `mv` 成 `.1`（`build-dist.sh` 已内置）。
3. **系统层轮转**：生产安装 logrotate（200M / rotate 3 / compress / copytruncate），deploy 脚本用 `--logrotate` 一并写入 `/etc/logrotate.d/`。

运维注意：

- 大日志在服务运行时可直接 `truncate -s 0 runtime/logs/stdout.log`（进程以追加模式持有 fd，截断安全），无需停服。
- 首次部署的 `.env` 通常不会被发版脚本覆盖（防止覆盖线上配置），换机后必须核对 `APP_ENV`、`REDIS_HOST`、`REDIS_PORT` 等连接项；把开发机地址带上线是最常见的日志风暴根因。
- 限流只治标，日志里的 `RedisException`/`DNS Lookup resolve failed` 等必须回到依赖服务本身修复。

## 六、排障技巧

- 运行时错误先看 `dist/runtime/logs/`；AOT 编译函数没有 Zend 行号，告警位置会归到调用点行，别被误导
- 杀进程用 `ss -tlnp | grep <端口>` 拿 pid；`pgrep -f` 会匹配到自身命令行
- 并行测试：拷 dist 副本到 /tmp，改 `.env` 的 `HTTP_PORT` 即可起第二实例；start.sh 校验 pid 文件里的进程 exe 是否指向当前目录，拷包自带旧 pid 不会误杀原实例，未改端口会直接报占用退出
- AOT 排障三板斧：① 合成最小复现（/tmp 下 4 文件以内）逐步逼近真实场景；② 手动跑 tpc.php 保留 `build/typephp/` 中间产物，直接读生成的 `.cc` 看是直接调用还是 `callScoped` 动态分派；③ 编译器是 PHP 写的，可临时在 Preprocessor/Translator 里加 `fwrite(STDERR,...)` 观察内部状态（用完即删）

## 七、编译器 bug 台账（速查）

| 问题 | 状态 | 追踪 | 项目侧兜底 |
|---|---|---|---|
| trait 嵌套 use 丢命名空间 | ✅ 已修复 | gh-38 / 8d745d89 | 无需 |
| trait 内 use 二次解析（双前缀） | ✅ 已修复 | 7bdb6dcd | 无需 |
| 赋值表达式直接当方法接收者 | ✅ 已修复 | gh-41 / 678cc19d | 无需（低版本拆两行） |
| override 标记依赖预处理顺序 | ✅ 已修复（PR 已合并） | typephp#42 / 8c0d52d3 | 无需 |
| `func_get_args/func_num_args` 省略可选参数 | ⚠️ 官方有意设计（仅修 C++ 编译，语义不改） | typephp#43 / `10ecb944` | 显式 `...$args`；Hyperf Model 用 hyperf#7803/fork |
| `toString()` 等保留方法带参数 | ❌ 官方 not planned | typephp#192 | 无参数精确签名；需要参数改名 |
| trait 组合的 protected 跨实例调用误判越权 | ✅ 已修复 | gh-67 / 456f1a38 | 无需 |
| for 循环步进 `+=` 回归 | ✅ 已修复 | typephp#68 | 无需 |
| trait 方法覆盖父类继承方法丢失 | ✅ 已修复 | typephp#75 / d39bd7fd | 无需（旧版本见 2.4 节模板） |
| `class_uses_recursive()` 对 AOT 类返回空 | ✅ 已修复（编译期保留 trait 元数据） | typephp#76 / 59ef0885 | 无需（旧版本见 2.4 节模板） |
| vendor 符号编译期解析 | ❌ 未支持 | — | 手工拉 sources（第三节） |
| `embedded-files` 下 `compact/extract/get_defined_vars` 丢 CV | ✅ 官方已修复（原生 opcode 编译） | typephp#200 / `e5fd0b38` | 无需（工具链须含该修复，`--embed` 构建前校验），见 5.1 节 |

## 八、预期收益与定位

同机压测（50 次顺序请求取 p50）：编译版与源码版差距约 17%（编译版略慢），瓶颈在编译态↔Zend vendor 跨界调用与 I/O。**TypePHP 对业务项目的核心价值是分发 + 闭源，不是性能**。
