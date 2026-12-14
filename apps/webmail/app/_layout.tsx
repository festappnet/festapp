import { useLayoutEffect } from 'react';
import { installMailHistory } from '../src/mailRoute';
import { Slot } from 'expo-router';
import '../src/web.css';

export default function Layout() {
  useLayoutEffect(installMailHistory, []);
  return <Slot />;
}
