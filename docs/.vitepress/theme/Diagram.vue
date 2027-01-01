<script setup lang="ts">
import { onMounted, ref } from "vue";
const props = defineProps<{ graph: string }>();
const target = ref<HTMLElement>();
onMounted(async () => {
  const { default: mermaid } = await import("mermaid");
  mermaid.initialize({ startOnLoad: false, securityLevel: "strict", theme: "neutral" });
  if (target.value) await mermaid.run({ nodes: [target.value] });
});
</script>
<template><pre ref="target" class="diagram">{{ props.graph }}</pre></template>
