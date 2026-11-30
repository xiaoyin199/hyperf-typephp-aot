# hyperf-typephp-aot

Hyperf 项目使用 [TypePHP](https://github.com/swoole/typephp)（Swoole 出品的 PHP AOT 编译器）编译为**原生二进制**的完整适配方案与实战规范。

把 Hyperf 应用编译成单个可执行文件：业务 PHP 代码翻译成 C++ 编入二进制，vendor/config 由内置 Zend 运行时动态加载。产物拷走即跑；开启**全静态链接**（musl）后更是零依赖——目标机器连 PHP 都不用装，Alpine、Debian、任意 glibc 版本通吃。

本仓库沉淀自一个真实上线的 Hyperf 3.2 生产项目（PHP 8.4/8.5 双版本工具链验证）的完整适配过程，包含：

- **代码红线清单**——哪些 PHP 写法 TypePHP 编译不了，怎么改（含官方已修/未修 bug 对照）
- **框架机制冲突的标准解法**——`#[Inject]` 属性注入、`__DIR__` 固化、代理类、Model 继承链等
- **一键构建脚本**——代理生成 → 动态 yml → 编译 → 组包 → 打补丁，全自动
- **全静态编译指南**——用 [swoole-cli](https://github.com/swoole/swoole-cli) SDK 实现零依赖分发
- **真实案例台账**——一个 Hyperf 项目从零到编译通过、空容器分发实测的完整记录

## 目录

| 文件 | 说明 |
|------|------|
| `SKILL.md` | 核心规范文档。**可直接作为 AI Agent Skill 使用**（见下文） |
| `build-dist.sh` | 一键编译组包脚本模板（代理接管、yml 动态重写、组包、补丁全自动） |
| `typephp.yml` | 编译配置模板（sources/ignore 组织规则见 SKILL.md） |
| `docs/case-study.md` | 实战案例：某生产项目的适配台账与踩坑记录 |

## 快速上手

前置条件：

- TypePHP 编译器与工具链（按其官方文档安装；目录布局见下方「环境与路径规范」）
- Hyperf 3.x 项目
- 全静态编译另需：clang + swoole-cli SDK（构建方法见 `docs/case-study.md`）

步骤（详细版见 SKILL.md 的迁移 checklist）：

```bash
# 1. 把模板放进你的 Hyperf 项目根目录
cp build-dist.sh typephp.yml /path/to/your-hyperf-project/

# 2. 按 SKILL.md 第一节红线检查/修改代码写法（编译器报错是最准的扫描器）

# 3. 一键编译 + 组包（默认全静态）
cd /path/to/your-hyperf-project
./build-dist.sh

# 4. 产物 build/dist/ 整个目录拷走即可运行
./build/dist/start.sh start     # start | stop | restart | status；无参数=restart

# --bundle 单文件产物同样带 start.sh；由 .env 的 SERVER_DAEMONIZE 控制前后台
# 首启会物化 config/public/字体/scan.cache 并写 .bundle-version；
# 之后版本不变且文件齐全时只重启进程；文件被误删会自动从二进制补回
cd build/dist && ./start.sh start
```

## 环境与路径规范

脚本按固定目录布局查找工具链和产物。换机器时保持同样的布局即可，所有路径都可用环境变量覆盖。

### `~/.typephp/` 目录结构

```
~/.typephp/
├── bin/
│   └── g++                          # 编译包装器：-fpermissive + rpath，最终 exec 系统 /usr/bin/g++
├── lib/conf.d/                      # 预留
├── php{84,85}/                      # 每个 PHP 版本一份
│   ├── bin/php                      # 目标版本 PHP CLI
│   ├── bin/php-config               # 取 include/lib 路径
│   └── lib/libphp.so -> /usr/lib/libphp8.x.so   # 指向宿主 PHP embed 库（软链，不是副本）
├── phpx{84,85}/
│   ├── include/                     # PHPX 头文件
│   ├── lib/libphpx.so               # 动态 PHPX 运行时（glibc）
│   ├── src/                         # PHPX 源码（含编译期 misc 生成物）
│   ├── thirdparty/                  # mpdecimal 等第三方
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

`{ver}` 为 PHP 的 major.minor（`84` / `85`）。根目录可用 `TYPEPHP_HOME` 覆盖，单个路径用
`PHP_HOME` / `PHPX_HOME` / `PHPX_CC` 覆盖。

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
- **`build/` 正常只有两项**：`dist/` + `typephp/cache/`。日志、旧缓存备份等均为人工产物，可随时删；`cache/` 删了只影响下次编译耗时，不影响产物。

### 能不能直接拷到别的 Linux 服务器？

分三种东西看：

| 拷什么 | 能否直接用 | 说明 |
|---|---|---|
| `phpx{ver}/full-static/sdk/` | 可以（linux-x64） | 纯头文件 + musl 静态库 + 启动文件，不依赖目标机 glibc；但仍需目标机有 clang 和完整 TypePHP 工具链才能编译 |
| 整个 `~/.typephp/` | 仅同发行版/同 ABI 可试 | `php{ver}/lib/libphp.so` 是指向宿主 `/usr/lib/libphp8.x.so` 的软链；`libphpx.so` 依赖宿主 glibc/gmp/mpfr/libstdc++。换发行版或大版本应重建 |
| 全静态编译产物 `build/dist/` | 可以（linux-x64） | 单二进制 `statically linked`，目标机不需要 PHP、不挑 glibc/musl；必须整个 `dist/` 一起拷（vendor/config/public/.env/php.ini/start.sh） |

> `php{ver}/lib/libphp.so` 是系统包 `libphp8.x-embed` 的软链，不是 TypePHP 的编译产物。
> 拷软链到别的机器无效；拷实体 `.so` 也仍受宿主 glibc/依赖库/ABI 限制。全静态编译不读它（用 SDK 的 `libphp.a`），只有动态编译才需要。

全静态产物的边界：

- **架构**：当前 SDK 是 `linux-x64`，只能跑 x86_64；arm64/aarch64 需要按同流程重建 SDK。
- **运行时**：PHP 内核版本由 SDK 决定（当前 8.4.27），与目标机、宿主机的 PHP 版本无关。
- **验证**：`file build/dist/$APP_NAME` 应为 `statically linked`，`ldd` 应为 `not a dynamic executable`；最终以空 alpine 容器挂载 `dist/` 实跑为准。
- **动态模式**（`--no-full-static`）不适用：产物依赖目标机的 glibc 和 `typephp-lib`，不能“拷哪都跑”。

## 工具链位置与 `typephp` 命令

工具链按**约定布局**放好即可零参数使用（`TYPEPHP_HOME` 默认 `~/.typephp`）：

```
$TYPEPHP_HOME/
├── php{ver}/            # PHP 前缀
├── phpx{ver}/           # PHPX 前缀（include/、lib/libphpx.so、src/、thirdparty/、full-static/sdk/）
├── bin/g++              # 编译器包装器
└── swoole-typephp/      # 编译器源码（含 bin/tpc.php）
```

不按这个布局也没关系：用 `TYPEPHP_SRC` 传自己的源码目录，或直接用 `TPC_BIN` 指向任意编译器。
源码仓库放在别处时，软链 `ln -s /path/to/swoole-typephp $TYPEPHP_HOME/swoole-typephp` 也算遵循布局。
之后落成 PATH 里的统一入口 `~/.local/bin/typephp`：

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

原理只有三步：

1. `php -r 'echo PHP_MAJOR_VERSION . PHP_MINOR_VERSION;'` 取当前 PATH 里 `php` 的 major.minor（如 `85`）；
2. 按 `TYPEPHP_HOME` 拼出 `PHP_HOME=$TYPEPHP_HOME/php85`、`PHPX_HOME=$TYPEPHP_HOME/phpx85`、`PHPX_CC=$TYPEPHP_HOME/bin/g++`；
3. 带着这三个变量执行 `TPC_BIN` 或 `$TYPEPHP_SRC/bin/tpc.php`（默认 `$TYPEPHP_HOME/swoole-typephp`），参数原样透传。

所以版本完全由“当前 php”决定：`changephp85` 后 `typephp typephp.yml` 走 8.5 工具链，`changephp84` 后走 8.4，
不需要每次手工导出环境变量。自己编译的 PHP / PHPX 只要放进对应目录，这套命令就能直接用。
路径不在默认位置时，用 `TYPEPHP_HOME` / `TYPEPHP_SRC` / `PHP_HOME` / `PHPX_HOME` / `PHPX_CC` /
`TPC_BIN` 覆盖，脚本本身不用改。

### 不想用这套路径？

`typephp` 入口只是语法糖，`tpc.php` 真正认的是三个环境变量，用自己的路径等价于：

```bash
PHP_HOME=/opt/php85 \
PHPX_HOME=/opt/phpx85 \
PHPX_CC=/opt/typephp-g++ \
php /path/to/swoole-typephp/bin/tpc.php project.yml
```

`build-dist.sh` 内部也做了同样的探测（`PHP_BIN` → 版本 → `PHP_HOME/PHPX_HOME/PHPX_CC`，
编译器按 `TPC_BIN` > `TPC_WRAPPER` > PATH `typephp` > PATH `tpc` > `$TYPEPHP_SRC/bin/tpc.php`），
所以 `changephp85 && ./build-dist.sh` 不依赖任何 shell 函数；路径不同时用
`TYPEPHP_HOME` / `TYPEPHP_SRC` / `PHP_HOME` / `PHPX_HOME` / `PHPX_CC` / `TPC_BIN` 覆盖即可。

> 也可以不用可执行文件、改成 `~/.zshrc` 里的同名函数，但函数只对交互式 shell 生效
> （`[[ ]]` 需 zsh/bash），CI/非交互脚本不会加载；两种方式逻辑一致，别各自硬编码路径。

## 作为 AI Agent Skill 使用

本仓库就是一个现成的 Agent Skill（Claude Code / Kimi Code 等通用）：

```bash
git clone https://github.com/xiaoyin199/hyperf-typephp-aot.git ~/.agents/skills/hyperf-typephp-aot
```

之后让 AI 帮你做 Hyperf 项目的 TypePHP 适配时，它会自动遵循 SKILL.md 里的红线、解法与验收标准（包括「空容器实测才算分发成功」这类硬规矩）。

## 关键经验速览

- `#[Inject]` 属性注入在 AOT 下静默失效 → **代理类参与编译**接管（脚本已自动化，新增注入类零配置）
- `__DIR__`/`__FILE__` 在编译期固化为开发机绝对路径 → 运行期资源一律 `BASE_PATH` 定位
- `func_get_args()` 隐式接参、参数重赋值类型变化、给无参方法传参 → 改写或进 ignore
- `swoole.use_shortname` 是 PHP_INI_SYSTEM（swoole ≥6.2.2 默认变回 On）→ dist 必须带 `php.ini` + `PHPRC`
- 单文件/嵌入模式：`scan.cache` 要在嵌入前清空 [1]/[2]，dist `.env` 必须 `SCAN_CACHEABLE=true`，否则启动重扫会报 `Class ... Trait not exist`
- `embedded-files` 间接变量（typephp#200）：官方已用“原生 opcode 编译 + 缓存失效修复”解决（`e5fd0b38`）；`--embed` 构建前校验工具链含该修复，无本地补丁
- 分发验收必须**空容器实测**（alpine + 挂载 dist）——宿主机自测发现不了路径固化类问题

## 适用版本

- TypePHP 0.6.8+ / master（部分官方 bug 修复需要新版，见 docs 案例的 issue 状态表）
- Hyperf 3.1/3.2
- PHP 8.3 / 8.4 / 8.5（全静态产物的 PHP 版本由 SDK 决定）

## License

[MIT](LICENSE)
