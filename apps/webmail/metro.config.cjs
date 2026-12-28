const path = require('node:path');
const { getDefaultConfig } = require('expo/metro-config');
const config = getDefaultConfig(__dirname);
config.watchFolders.push(
  path.resolve(__dirname, '../../supabase/functions/_shared'),
  path.resolve(__dirname, '../../assets/icons'),
);
config.resolver.nodeModulesPaths = [path.join(__dirname, 'node_modules')];
module.exports = config;
