# TypePHP 补丁目录

## typephp-embedded-indirect-vars.patch（遗留补丁）

- 对应上游 issue #200（`embedded-files` 下 `compact/extract/get_defined_vars/func_get_args` 的 CV 被优化器消除）。
- 2026-11-30 上游已关闭相关 PR：官方按维护方案调整，改由**独立的原生 opcode 编译方案 + 缓存失效修复**统一解决，并压成一个提交合入 master。
- 因此长期方案是**升级 typephp**，本补丁只为未包含官方修复的旧工具链保留，不再长期维护。

判断是否需要：

```bash
grep -q TYPEPHP_EMBED_KEEP_INDIRECT_VARS src/Build/EmbeddedOpcodeGenerator.php \
  && echo "已打旧补丁" || echo "无旧补丁：优先升级官方 master"
```

应用（仅旧版）：

```bash
git apply patches/typephp-embedded-indirect-vars.patch
```

`build-dist.sh --embed/--bundle` 找不到该 marker 时**只提示不阻断**（官方新方案没有这个 marker）；
需要强制校验旧补丁时设 `REQUIRE_LEGACY_EMBED_PATCH=1`。

升级到官方修复版后仍需实测：登录、`project/list`、代理构造函数/模板转发里的
`compact()` / `func_get_args()` 路径，以及 `--bundle` 首启物化 + `SCAN_CACHEABLE=true`。
