import react from "@vitejs/plugin-react";
import { defineConfig, lazyPlugins } from "vite-plus";

// https://viteplus.dev/config/
export default defineConfig({
  // NEXT_PUBLIC_* comes from the Vercel ↔ Supabase integration; only public keys use it.
  envPrefix: ["VITE_", "NEXT_PUBLIC_"],
  fmt: {
    ignorePatterns: [
      "public/data/**",
      "server/db/seeds/**",
      "data/**",
      "dist/**",
      ".impeccable/**",
      "PRODUCT.md",
      "README.md",
      "DESIGN.md",
      "docs/**",
    ],
  },
  lint: {
    ignorePatterns: ["dist/**", "public/data/**", ".impeccable/**"],
    plugins: ["react", "typescript", "oxc"],
    rules: {
      "react/rules-of-hooks": "error",
      "react/only-export-components": [
        "warn",
        {
          allowConstantExport: true,
          // Context hooks live next to their provider; tiny helpers next to their component.
          allowExportNames: [
            "useData",
            "useMarket",
            "useFocus",
            "groupColor",
            "sealGeometry",
            "PERIODS",
            "periodStart",
          ],
        },
      ],
      "vite-plus/prefer-vite-plus-imports": "error",
    },
    options: {
      typeAware: true,
      typeCheck: true,
    },
    jsPlugins: [
      {
        name: "vite-plus",
        specifier: "vite-plus/oxlint-plugin",
      },
    ],
  },
  test: {
    include: ["src/**/*.test.ts", "scripts/**/*.test.ts", "server/**/*.test.ts"],
  },
  // `vp pack`: the Node server and the admin CLI with their dependencies, so the Docker image
  // needs no node_modules.
  pack: {
    entry: { index: "server/node.ts", admin: "server/admin/admin.ts" },
    outDir: "dist-server",
    platform: "node",
    format: "esm",
    target: "node26",
    tsconfig: "server/tsconfig.json",
    sourcemap: true,
    dts: false,
    fixedExtension: false,
    // Rolldown gives the bundled CommonJS dependencies their require().
    deps: { alwaysBundle: [/./], onlyBundle: false },
  },
  server: {
    proxy: {
      // The API runs apart in development: `pnpm dev:api` (port 3001), or
      // another deployment through API_PROXY_TARGET.
      "/api": {
        target: process.env.API_PROXY_TARGET ?? "http://localhost:3001",
        changeOrigin: true,
      },
    },
  },
  plugins: lazyPlugins(() => [react()]),
});
