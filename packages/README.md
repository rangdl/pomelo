# packages

本目录存放以本地 path 依赖引入的模块。`quickjs_engine` 随主仓提交；`pomelo-plugin` 已拆分为独立仓库，不随主仓提交。

## pomelo-plugin（PM 插件模板 + 酷狗插件）

- 仓库地址：https://github.com/rangdl/pomelo-plugin
- 主仓 `.gitignore` 已忽略 `packages/pomelo-plugin/`，克隆后不会在主仓产生改动。

### 获取

```powershell
cd packages
git clone https://github.com/rangdl/pomelo-plugin.git pomelo-plugin
```

后续更新：

```powershell
cd packages/pomelo-plugin
git pull
```

### 构建与测试

```powershell
cd packages/pomelo-plugin
npm install
npm run build        # 生成 dist/plugin.js（模板）
npm run build:kugou  # 生成 dist/kugou.js（酷狗音乐）与 dist/kugou-concept.js（酷狗概念版）
npm test
```

仓库已包含构建产物 `dist/`，也可以直接用 Pomelo 导入 `dist/kugou.js` 或 `dist/kugou-concept.js`。
两个插件各自独立实现，平台参数不同。

插件规范见 [plugin-format.md](https://github.com/rangdl/pomelo-plugin/blob/main/docs/plugin-format.md)。
