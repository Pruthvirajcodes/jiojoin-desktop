import { resolve } from "node:path";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig } from "electron-vite";

const shared = resolve(import.meta.dirname, "src/shared");

export default defineConfig({
  main: {
    define: { __BLOOD_SHA256__: JSON.stringify(process.env.JIOJOIN_BLOOD_SHA256 ?? "") },
    resolve: { alias: { "@shared": shared } },
  },
  preload: {
    resolve: { alias: { "@shared": shared } },
    build: {
      // Sandboxed preload scripts must be CommonJS.
      rollupOptions: { output: { format: "cjs", entryFileNames: "[name].cjs" } },
    },
  },
  renderer: {
    resolve: {
      alias: { "@": resolve(import.meta.dirname, "src/renderer/src"), "@shared": shared },
    },
    plugins: [react(), tailwindcss()],
  },
});
