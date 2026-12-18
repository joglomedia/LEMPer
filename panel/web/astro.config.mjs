import { defineConfig } from "astro/config";
import svelte from "@astrojs/svelte";
import { readFile, writeFile, readdir } from "node:fs/promises";

// Go supplies the authenticated shell. Externalize Astro's bootstrap so the
// browser can enforce the panel's existing ban on inline scripts and styles.
const embedded = {
  name: "lemper-embed",
  hooks: {
    "astro:build:done": async ({ dir }) => {
      const assets = new URL("assets/islands/", dir);
      const files = (await readdir(assets)).sort();
      let runtime;
      for (const [name, route] of [["stack", "index.html"], ["activity", "activity/index.html"]]) {
        const path = new URL(route, dir);
        const scripts = [], styles = [];
        const fragment = (await readFile(path, "utf8"))
          .replace(/^<!DOCTYPE html>/i, "")
          // The generated UID depends on the checkout path. Each page hosts one island.
          .replace(/<astro-island uid="[^"]+"/, '<astro-island uid="' + name + '"')
          .replace(/<script>([\s\S]*?)<\/script>/g, (_, source) => { scripts.push(source); return ""; })
          .replace(/<style>([\s\S]*?)<\/style>/g, (_, source) => { styles.push(source); return ""; });
        if (!scripts.length || !fragment.includes("<astro-island") || /<(script|style)\b/.test(fragment))
          throw new Error("Unexpected Astro bootstrap markup");
        const bootstrap = scripts.join(";\n");
        if (runtime && runtime !== bootstrap) throw new Error("Inconsistent island runtime");
        runtime = bootstrap;
        await writeFile(new URL(name + ".css", assets), styles.join("\n"));
        const css = [name + ".css", ...files.filter(file => file.endsWith(".css"))];
        const links = css.map(file => '<link rel="stylesheet" href="/assets/islands/' + file + '">');
        await writeFile(path, links.join("") +
          '<script defer src="/assets/islands/runtime.js"></script>' + fragment);
      }
      await writeFile(new URL("runtime.js", assets), runtime);
    }
  }
};

export default defineConfig({
  integrations: [svelte(), embedded],
  outDir: "../internal/server/assets/web",
  build: { assets: "assets/islands", inlineStylesheets: "never" },
  vite: { build: { assetsInlineLimit: 0, emptyOutDir: true } },
});
