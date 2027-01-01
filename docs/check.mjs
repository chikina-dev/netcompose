import { readFileSync, readdirSync } from "node:fs";
import { deepStrictEqual, ok } from "node:assert/strict";

function pages(dir = ".") {
  return readdirSync(dir, { withFileTypes: true })
    .flatMap((file) => {
      if (file.name.startsWith(".") || ["node_modules", "public", "en"].includes(file.name))
        return [];
      const name = dir === "." ? file.name : dir + "/" + file.name;
      if (file.isDirectory()) return pages(name);
      return file.name.endsWith(".md") ? [name] : [];
    })
    .sort();
}
const read = (file) => readFileSync(file, "utf8");
const source = pages();
const examples = (text) => text.match(/^```[^\n]*\n[\s\S]*?^```$/gm) ?? [];
const readme = read("../README.md");
const english = read("../README.en.md");
deepStrictEqual(examples(readme), examples(english), "README examples");
ok(readme.includes("(README.en.md)") && english.includes("(README.md)"));
deepStrictEqual(
  pages("en").map((s) => s.slice(3)),
  source,
  "Language editions have different pages",
);
for (const file of source) {
  const jp = read(file).replace("<!--@include: ../../CONTRIBUTING.md-->", () =>
    read("../CONTRIBUTING.md"),
  );
  const en = read("en/" + file);
  const options = (s) =>
    Array.from(s.matchAll(/(?<![a-zA-Z0-9-])(--?[a-zA-Z][\w-]*)\b/gm), (m) => m[1]).sort();
  deepStrictEqual(examples(jp), examples(en), file + " examples");
  deepStrictEqual(options(jp), options(en), file + " command flags");
  if (file.startsWith("reference/")) {
    const keys = (s) => Array.from(s.matchAll(/^\| `([^`]+)` \|/gm), (m) => m[1]);
    deepStrictEqual(keys(jp), keys(en), file + " reference entries");
  }
  ok(jp.trim() && en.trim(), file + " empty");
}
for (const [page, example] of [
  ["lab", "two-node"],
  ["development", "development"],
]) {
  ok(
    read("guide/" + page + ".md").includes(read("../Examples/" + example + "/compose.yml").trim()),
    page + " must match its runnable example",
  );
}
console.log(source.length + " bilingual pages checked");
