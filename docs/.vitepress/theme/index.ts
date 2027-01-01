import DefaultTheme from "vitepress/theme";
import { h } from "vue";
import { useData } from "vitepress";
import Diagram from "./Diagram.vue";
import "./style.css";

export default {
  extends: DefaultTheme,
  enhanceApp({ app }) {
    app.component("Diagram", Diagram);
  },
  Layout() {
    const { lang } = useData();
    return h(DefaultTheme.Layout, null, {
      "doc-before": () =>
        lang.value === "en" &&
        h(
          "p",
          { class: "translation" },
          "Translated from Japanese using AI. The Japanese text is authoritative.",
        ),
    });
  },
};
