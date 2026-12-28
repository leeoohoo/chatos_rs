// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  server: {
    port: 39251,
    proxy: {
      '/api': {
        target: process.env.CHATOS_WEBSITE_DEV_BACKEND || 'http://127.0.0.1:39250',
        changeOrigin: true,
      },
    },
  },
});
