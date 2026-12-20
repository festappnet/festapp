import assert from 'node:assert/strict';
import test from 'node:test';
import { newsletterCampaignDisplayState } from './newsletterApi';

test('queued newsletters display as completed once all recipients have a sending outcome', () => {
  assert.equal(newsletterCampaignDisplayState({ state: 'queued', counts: { open: 1 } }), 'completed');
  assert.equal(newsletterCampaignDisplayState({
    state: 'queued', counts: { accepted: 2, bounce: 1, skipped: 1 },
  }), 'completed');
});

test('newsletter status keeps pending, active, unknown and stopped campaigns distinct', () => {
  assert.equal(newsletterCampaignDisplayState({ state: 'queued', counts: {} }), 'queued');
  assert.equal(newsletterCampaignDisplayState({ state: 'queued', counts: { waiting: 2 } }), 'queued');
  assert.equal(newsletterCampaignDisplayState({ state: 'queued', counts: { open: 1, waiting: 1 } }), 'sending');
  assert.equal(newsletterCampaignDisplayState({ state: 'queued', counts: { sending: 1 } }), 'sending');
  assert.equal(newsletterCampaignDisplayState({ state: 'queued', counts: { open: 1, unavailable: 1 } }), 'unknown');
  assert.equal(newsletterCampaignDisplayState({ state: 'stopped', counts: { open: 1 } }), 'stopped');
});
