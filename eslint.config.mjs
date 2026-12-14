import { defineConfig, globalIgnores } from "eslint/config";
import nextVitals from "eslint-config-next/core-web-vitals";
import nextTs from "eslint-config-next/typescript";

const eslintConfig = defineConfig([
  ...nextVitals,
  ...nextTs,

  // CommonJS is intentional in Node.js test files.
  {
    files: ["tests/**/*.cjs"],
    languageOptions: {
      sourceType: "commonjs",
    },
    rules: {
      "@typescript-eslint/no-require-imports": "off",
    },
  },

  // Ignore generated output, not application source.
  globalIgnores([
    ".next/**",
    "out/**",
    "build/**",
    "next-env.d.ts",
    "public/cinematic-pool/assets/**",
        "_backup/**",
    "**/*.backup.*",
    "**/*backup*/**",
  ]),
]);

export default eslintConfig;
