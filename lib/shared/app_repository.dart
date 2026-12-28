/// 应用仓库与 GitHub API 地址的单一来源。
///
/// 仓库名与项目实际仓库保持一致（`git remote origin`，也是发版工作流
/// `.github/workflows/releases.yml` 里的 `GITHUB_REPOSITORY`）。应用内
/// 「检查更新」与关于页都从这里取，不在请求或界面里散写字符串；需要指向
/// 镜像或测试仓库时可用 `--dart-define=POMELO_GITHUB_REPO=owner/repo` 覆盖。
library;

/// 仓库 slug（`owner/repo`）。
const String kPomeloGithubRepo = String.fromEnvironment(
  'POMELO_GITHUB_REPO',
  defaultValue: 'rangdl/pomelo',
);

/// GitHub REST API 根地址（GitHub Enterprise / 本地 mock 可通过 dart-define 覆盖）。
const String kPomeloGithubApiBase = String.fromEnvironment(
  'POMELO_GITHUB_API_BASE',
  defaultValue: 'https://api.github.com',
);
