import { defineConfig } from "vite-plus";
export default defineConfig({
  fmt: {
    ignorePatterns: ["**/*.md", "package-lock.json", ".vitepress/dist/**", ".vitepress/cache/**"],
  },
  lint: { ignorePatterns: [".vitepress/dist/**", ".vitepress/cache/**"] },
});
