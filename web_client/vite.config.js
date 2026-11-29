import { defineConfig } from 'vite';
import fs from 'fs';
import path from 'path';
import { APP_VERSION } from './src/version.js';

export default defineConfig({
  server: {
    host: true, // Expose to network
    port: 5173, // Default, but explicit is good
    proxy: {}
  },
  configureServer: (server) => {
    server.middlewares.use((req, res, next) => {
      console.log('>> [Vite Req]', req.method, req.url);
      next();
    });
  },
  build: {
    assetsDir: 'web-assets',
    manifest: true,
    rolldownOptions: {
      preserveEntrySignatures: 'exports-only',
      input: { index: path.resolve('index.html'), landing: path.resolve('src/marketing/landing.js'), help: path.resolve('src/marketing/help.js'), occasionCardPreview: path.resolve('occasion-card-preview.html'),
        paymentReturnMeasurement: path.resolve('src/components/forms/payment_return_measurement.js') },
      output: {
        // The Flutter shell imports the no-store return entry by name. Other
        // entries keep versioned paths so cached failures do not survive releases.
        entryFileNames: chunk => chunk.name === 'paymentReturnMeasurement' ? 'payment-return-measurement.js' :
          `web-assets/[name]-[hash]-${APP_VERSION.replace('+', '-')}.js`,
      },
    }
  }
});
