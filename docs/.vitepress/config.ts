import { defineConfig, type DefaultTheme } from "vitepress";

const sections = [
  [
    "guide",
    "ガイド",
    "Guide",
    [
      ["start", "インストールと更新", "Installation and updates"],
      ["lab", "Mac と 2 台の VM", "Your Mac and two VMs"],
      ["development", "開発とビルド", "Development and builds"],
      ["recovery", "トラブルシューティング", "Troubleshooting"],
    ],
  ],
  [
    "reference",
    "リファレンス",
    "Reference",
    [
      ["cli", "コマンド", "Commands"],
      ["compose", "Compose YAML", "Compose YAML"],
      ["network", "ネットワーク", "Networking"],
      ["restart", "再起動と状態", "Restart and status"],
    ],
  ],
  [
    "philosophy",
    "設計原則",
    "Philosophy",
    [
      ["ownership", "状態と所有権", "State and ownership"],
      ["recovery", "障害と検証", "Failures and verification"],
    ],
  ],
  [
    "architecture",
    "アーキテクチャ",
    "Architecture",
    [
      ["process", "プロセスと通信", "Processes and IPC"],
      ["lifecycle", "ライフサイクル", "Lifecycle"],
      ["network", "VM とネットワーク", "VMs and networking"],
      ["storage", "永続化と復旧", "Storage and recovery"],
      ["images", "イメージと BuildKit", "Images and BuildKit"],
      ["verification", "形式検証", "Formal verification"],
    ],
  ],
  [
    "development",
    "開発者向け",
    "Contributing",
    [["contributing", "開発・検査・リリース", "Build, test and release"]],
  ],
] as const;

function localized(en: boolean): DefaultTheme.Config {
  const side = sections.map(([path, jp, english, pages]) => ({
    text: en ? english : jp,
    items: pages.map(([slug, j, e]) => ({
      text: en ? e : j,
      link: (en ? "/en/" : "/") + path + "/" + slug,
    })),
  }));
  return {
    nav: [
      ...side.map((group) => ({ text: group.text, link: group.items[0].link })),
      { text: "v0.2.0", link: "https://github.com/chikina-dev/netcompose/releases/tag/v0.2.0" },
    ],
    sidebar: side,
    outline: { label: en ? "On this page" : "このページ" },
    docFooter: { prev: en ? "Previous" : "前のページ", next: en ? "Next" : "次のページ" },
    footer: {
      message: en
        ? "AI translation from Japanese. The Japanese documentation is authoritative."
        : "Apple Silicon · macOS 26+",
    },
  };
}

export default defineConfig({
  title: "netcompose",
  base: "/netcompose/",
  cleanUrls: false,
  description: "Mac で固定 IP を使う Compose 環境を構築する",
  locales: {
    root: { label: "日本語", lang: "ja", themeConfig: localized(false) },
    en: {
      label: "English",
      lang: "en",
      description: "Compose networks with static IPv4 addresses on Apple silicon.",
      themeConfig: localized(true),
    },
  },
  themeConfig: {
    logo: "/mark.svg",
    search: { provider: "local" },
    socialLinks: [{ icon: "github", link: "https://github.com/chikina-dev/netcompose" }],
  },
});
