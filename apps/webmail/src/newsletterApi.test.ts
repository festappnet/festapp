import assert from 'node:assert/strict';
import test from 'node:test';
import { NewsletterError, newsletterCampaignDisplayState, newsletterError, newsletterTestAvailabilityText, type TestAvailability } from './newsletterApi';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';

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

test('newsletter review distinguishes mailbox verification, shared capacity, and the next rolling test slot', () => {
  const ready: TestAvailability = { status: 'ready', limit: 20, remaining: 17, retryAt: null };
  assert.equal(newsletterTestAvailabilityText(ready), m.newsletterTestsRemaining({ remaining: 17, limit: 20 }));
  assert.equal(newsletterTestAvailabilityText({ ...ready, status: 'unverified' }), m.newsletterTestUnverified());
  assert.equal(newsletterTestAvailabilityText({ ...ready, status: 'capacity' }), m.newsletterTestCapacity());
  const retryAt = '2026-12-21T22:22:27.646Z';
  const time = new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' }).format(new Date('2026-12-21T22:23:00Z'));
  const limit: TestAvailability = { status: 'daily_limit', limit: 20, remaining: 0, retryAt };
  assert.equal(newsletterTestAvailabilityText(limit), m.newsletterTestRetryAt({ time }));
  assert.equal(newsletterError(new NewsletterError('newsletter_test_limit', limit)), m.newsletterTestRetryAt({ time }));
});
