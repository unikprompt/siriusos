import { defineConfig } from 'vitest/config';
import path from 'path';

// git exports GIT_DIR (and friends) to hooks. The pre-push hook runs this suite,
// and from a linked worktree GIT_DIR is an ABSOLUTE path into the real repo, so
// every `git init` / `git config` a test runs in its temp dir lands in the real
// .git/config instead (on 2026-12-01 that left the live repo with core.bare=true
// and user=Test). Drop them here so child git processes resolve the repo from
// their own cwd; test workers inherit this environment.
for (const name of Object.keys(process.env)) {
  if (name.startsWith('GIT_') && name !== 'GIT_EDITOR') delete process.env[name];
}

export default defineConfig({
  resolve: {
    alias: {
      // Matches the dashboard's tsconfig path alias so tests under
      // dashboard/src/**/__tests__ can import dashboard source via "@/…".
      '@': path.resolve(__dirname, 'dashboard/src'),
      // Dashboard tests need to resolve `next/server` and other Next deps
      // from dashboard/node_modules, because root's package.json does not
      // depend on Next.js.
      'next/server': path.resolve(__dirname, 'dashboard/node_modules/next/server.js'),
    },
  },
  test: {
    globals: true,
    testTimeout: 10000,
    include: [
      'tests/**/*.test.ts',
      'dashboard/src/**/__tests__/**/*.test.ts',
    ],
  },
});
