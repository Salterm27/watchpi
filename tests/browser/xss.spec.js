/**
 * Hostile input must render as text, never as markup.
 *
 * The audit found no XSS; these keep it that way by driving the channels
 * an attacker can actually reach, in a real browser:
 *   - a library title  (POST /api/library takes any title)
 *   - a folder name    (user-typed)
 *   - an inbox capture (anyone who can message the bot — the most exposed)
 *   - a poster path    (POST /api/library stores it verbatim)
 *
 * Each asserts the payload did NOT execute, no element was injected, and the
 * literal text is on screen — so a missing esc() fails here rather than
 * shipping.
 */

const { test, expect } = require('@playwright/test');
const { newProfile, setConfig, mockApis, openAs } = require('./helpers');

// if this ever runs, window.__xss is set and the assertions below catch it
const PAYLOAD = '<img src=x onerror="window.__xss=1">Pwned';
// folder names are capped at 40 chars by the API (real validation, not a bug),
// so that field needs a shorter payload that still executes if unescaped
const SHORT_PAYLOAD = '<img src=x onerror=window.__xss=1>Pwned';

/** true if the payload executed anywhere on the page */
const didExecute = page => page.evaluate(() => window.__xss === 1);
/** the payload's element, if the browser parsed it as markup rather than text */
const injected = page => page.locator('img[src="x"]').count();

test('a hostile library title renders as text', async ({ page, request }) => {
  const uid = await newProfile(request, `xss-lib-${Date.now()}`);
  await setConfig(request);
  await request.post(`/api/library?user=${uid}`,
    { data: { tmdb_id: 9001, media_type: 'movie', title: PAYLOAD } });

  await mockApis(page);
  await openAs(page, uid);
  await page.waitForSelector('#main .card');

  expect(await didExecute(page)).toBeFalsy();
  expect(await injected(page)).toBe(0);
  await expect(page.locator('#main .card .title')).toContainText('Pwned');
});

test('a hostile folder name renders as text', async ({ page, request }) => {
  const uid = await newProfile(request, `xss-folder-${Date.now()}`);
  await setConfig(request);
  await request.post(`/api/folders?user=${uid}`, { data: { name: SHORT_PAYLOAD, member_ids: [] } });

  await mockApis(page);
  await openAs(page, uid);
  await page.waitForSelector('.chips .chip');

  expect(await didExecute(page)).toBeFalsy();
  expect(await injected(page)).toBe(0);
  await expect(page.locator('.chips').first()).toContainText('Pwned');  // folder row, not the type row
});

test('a hostile inbox capture renders as text', async ({ page, request }) => {
  const uid = await newProfile(request, `xss-inbox-${Date.now()}`);
  await setConfig(request);
  await request.post(`/api/inbox?user=${uid}`, { data: { text: PAYLOAD, source: 'telegram' } });

  await mockApis(page, { search: [] });
  await openAs(page, uid);

  // the banner shows captured text …
  const banner = page.locator('.newband', { hasText: 'captured' });
  await expect(banner).toContainText('Pwned');
  expect(await didExecute(page)).toBeFalsy();
  expect(await injected(page)).toBe(0);

  // … and so does the sheet that resolves it
  await banner.click();
  await page.waitForSelector('#inbox-list');
  await expect(page.locator('#inbox-list')).toContainText('Pwned');
  expect(await didExecute(page)).toBeFalsy();
  expect(await injected(page)).toBe(0);
});

test('a hostile search result renders as text', async ({ page, request }) => {
  const uid = await newProfile(request, `xss-search-${Date.now()}`);
  await setConfig(request);
  // a compromised or mischievous upstream is a real source of hostile strings
  await mockApis(page, {
    search: [{ id: 9002, title: PAYLOAD, media_type: 'movie',
               poster_path: null, release_date: '2024-01-01' }],
  });
  await openAs(page, uid);

  await page.click('#tab-search');
  await page.fill('#q', 'anything');
  await page.waitForSelector('#results .card');

  expect(await didExecute(page)).toBeFalsy();
  expect(await injected(page)).toBe(0);
  await expect(page.locator('#results .card .title')).toContainText('Pwned');
});

test('a hostile poster path cannot break out of the src attribute', async ({ page, request }) => {
  const stamp = Date.now();
  const uid = await newProfile(request, `xss-poster-${stamp}`);
  const other = await newProfile(request, `xss-poster-other-${stamp}`);
  await setConfig(request);
  const movie = { tmdb_id: 9003, media_type: 'movie', title: 'Poster film',
                  poster_path: 'http://x.invalid/" onerror="window.__xss=1' };
  await request.post(`/api/library?user=${uid}`, { data: movie });
  const added = await request.post(`/api/library?user=${other}`, { data: movie });
  // the feed only shows what OTHER profiles watched
  const patched = await request.patch(`/api/library/${(await added.json()).id}?user=${other}`,
    { data: { watched: true } });
  expect(patched.ok()).toBeTruthy();

  await mockApis(page);
  await page.route('http://x.invalid/**', route => route.abort());  // fires onerror, if there is one
  await openAs(page, uid);

  const expectInert = async poster => {
    await expect(poster).toHaveAttribute('src', /x\.invalid/);  // the payload really is on screen
    expect(await page.locator('img[onerror]').count()).toBe(0);
    expect(await didExecute(page)).toBeFalsy();
  };

  await expectInert(page.locator('#main .card img').first());

  await page.click('#tab-feed');
  await expectInert(page.locator('.feed-item', { hasText: 'Poster film' }).locator('img').first());

  await page.click('#tab-tonight');
  await page.click('.chip:has-text("Whatever")');
  await page.click('.bigpick');
  await expectInert(page.locator('.tonight-card > img'));
});
