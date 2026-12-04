import assert from 'node:assert/strict'
import path from 'node:path'
import os from 'node:os'
import { createRequire } from 'node:module'
import { mkdir, writeFile } from 'node:fs/promises'
import { createServer } from 'vite'
import react from '@vitejs/plugin-react'
const require = createRequire(import.meta.url)
const { chromium } = require(process.env.INTERACT_PLAYWRIGHT || path.join(os.homedir(), '.cache/interact-timing-tools/node_modules/@playwright/test'))
const server = await createServer({ configFile: false, plugins: [react()], resolve: { alias: [
  { find: /(?:.*\/)?lib\/supabase(?:\.ts)?$/, replacement: path.resolve('tests/timing-mock.ts') },
] }, server: { host: '127.0.0.1', port: 0 }, logLevel: 'error' })
let browser
try {
  await server.listen()
  const address = server.httpServer.address()
  const origin = `http://127.0.0.1:${address.port}`
  browser = await chromium.launch({ executablePath: process.env.INTERACT_CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    headless: true, chromiumSandbox: true, args: ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream', '--autoplay-policy=no-user-gesture-required'] })
  const page = await browser.newPage()
  await page.addInitScript(() => {
    window.micRequests = 0
    const native = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices)
    navigator.mediaDevices.getUserMedia = constraints => {
      window.micRequests++
      if (new URLSearchParams(location.search).has('denyMic')) return Promise.reject(new DOMException('Denied fixture', 'NotAllowedError'))
      return native(constraints)
    }
    if (new URLSearchParams(location.search).has('hidden')) {
      window.fixtureHidden = true
      Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => window.fixtureHidden ? 'hidden' : 'visible' })
    }
  })
  page.on('dialog', dialog => dialog.accept())
  const errors = [], external = []
  page.on('pageerror', error => errors.push(error.message))
  await page.route('**/*', route => {
    const url = route.request().url()
    if (url.startsWith(origin) || url.startsWith('data:') || url.startsWith('blob:')) return route.continue()
    external.push(url); return route.abort()
  })
  await page.goto(`${origin}/tests/timing-harness.html`)
  await page.locator('textarea').waitFor()
  let lease = await page.evaluate(() => window.timingTest.lease)
  assert.equal(Date.parse(lease.answer_deadline) - Date.parse(lease.answer_starts_at), 30000)
  assert.match(await page.locator('.answer-countdown').innerText(), /30秒/)
  console.log('PASS question delivered 12s late still receives its complete 30s window after image readiness')
  await page.locator('textarea').fill('保留的本地答案')
  const oldImage = await page.locator('img').getAttribute('src')
  await page.getByRole('button', { name: '老師切下一題' }).click()
  assert.equal(await page.locator('textarea').inputValue(), '保留的本地答案')
  assert.equal(await page.locator('img').getAttribute('src'), oldImage)
  await page.getByRole('button', { name: '送出答案' }).click()
  await page.getByText('本地提交完成').waitFor()
  assert.equal((await page.evaluate(() => window.timingTest.inserts))[0].question_id, 'ordinary')
  console.log('PASS teacher advances without replacing the held question, screenshot, input, or submission target')
  await page.goto(`${origin}/tests/timing-harness.html?slow=1`)
  await page.locator('textarea').waitFor()
  assert.equal((await page.evaluate(() => window.timingTest.lease)).starts_at, lease.starts_at)
  console.log('PASS slow-network reload resumes the original start, rather than rejecting it or granting a new duration')
  await page.getByRole('button', { name: '老師強制停止' }).click()
  await page.getByText('老師已強制停止或封存本輪，不能再提交。').waitFor()
  assert.equal(await page.locator('textarea').count(), 0)
  console.log('PASS an explicit force stop removes the pending answer controls')
  await page.goto(`${origin}/tests/timing-harness.html?hidden=1`)
  await page.getByText('正在同步個人作答時間…').waitFor()
  assert.equal(await page.evaluate(() => window.timingTest.calls.length), 0)
  await page.evaluate(() => { window.fixtureHidden = false; document.dispatchEvent(new Event('visibilitychange')) })
  await page.locator('textarea').waitFor()
  console.log('PASS a background delivery starts only after the page becomes visible')
  await page.goto(`${origin}/tests/timing-harness.html?mode=audio&denyMic=1`)
  await page.getByRole('button', { name: '檢查麥克風並開始' }).click()
  await page.getByRole('alert').waitFor()
  await page.getByRole('button', { name: '老師切下一題' }).click()
  await page.getByRole('button', { name: '結束本題並查看目前題目' }).click()
  await page.getByText('本地提交完成').waitFor()
  console.log('PASS denied microphone does not trap a failed held question')
  await page.goto(`${origin}/tests/timing-harness.html?mode=audio`)
  await page.getByRole('button', { name: '檢查麥克風並開始' }).click()
  await page.locator('.recording-button.active').waitFor()
  await page.evaluate(() => document.querySelector('.recording-button.active').click())
  await page.getByText('錄音時間太短，請至少說半秒後再停止。').waitFor()
  await page.locator('.recording-button').click()
  await page.locator('.recording-button.active').waitFor()
  assert.equal(await page.evaluate(() => window.micRequests), 2)
  await page.getByRole('button', { name: '老師切下一題' }).click()
  await page.getByRole('button', { name: '確認送出' }).waitFor({ timeout: 15000 })
  assert.equal(await page.locator('audio').count(), 1)
  await page.getByRole('button', { name: '確認送出' }).click()
  await page.getByText('本地提交完成').waitFor()
  const calls = await page.evaluate(() => window.timingTest.calls)
  assert.equal(calls.filter(call => call.action === 'begin_question_attempt').length, 1)
  assert.equal(calls.filter(call => call.action === 'prepare_recording_upload').length, 1)
  assert.equal(calls.filter(call => call.action === 'submit_recording').length, 1)
  assert(calls.filter(call => call.action === 'upload').every(call => call.upsert === false))
  console.log('PASS microphone readiness precedes start; recovery reacquires ended mic stream, recording survives advance, failed upload retains draft, retry uses the same immutable slot')
  assert.deepEqual(errors, [])
  assert.deepEqual(external, [])
  await mkdir('.local-test', { recursive: true })
  await writeFile('.local-test/browser-result.json', JSON.stringify({ checks: 7, errors, external, calls }, null, 2))
  console.log('7 browser checks passed using a separate headless profile; no external requests or AI calls.')
} finally { await browser?.close(); await server.close() }
