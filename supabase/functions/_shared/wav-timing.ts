// The recorder produces PCM16 mono 16 kHz WAV. Read duration from the bytes,
// rather than accepting a shorter duration supplied by a modified browser.
export function wavDurationMs(bytes: Uint8Array): number {
  if (bytes.length < 44) throw new Error('錄音 WAV 資料不完整。')
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const text = (at: number, length: number) => String.fromCharCode(...bytes.subarray(at, at + length))
  if (text(0, 4) !== 'RIFF' || text(8, 4) !== 'WAVE' || view.getUint32(4, true) + 8 !== bytes.length) throw new Error('錄音 WAV 格式不正確。')
  let rate = 0, dataSize = 0
  for (let at = 12; at + 8 <= bytes.length;) {
    const size = view.getUint32(at + 4, true), start = at + 8
    if (start + size > bytes.length) throw new Error('錄音 WAV 資料不完整。')
    if (text(at, 4) === 'fmt ') {
      if (size < 16 || view.getUint16(start, true) !== 1 || view.getUint16(start + 2, true) !== 1 ||
        view.getUint32(start + 4, true) !== 16000 || view.getUint32(start + 8, true) !== 32000 ||
        view.getUint16(start + 12, true) !== 2 || view.getUint16(start + 14, true) !== 16) throw new Error('錄音須為 PCM16 單聲道 WAV。')
      rate = 32000
    }
    if (text(at, 4) === 'data') dataSize += size
    at = start + size + (size % 2)
  }
  if (!rate || !dataSize || dataSize % 2) throw new Error('錄音 WAV 沒有有效聲音資料。')
  return dataSize / rate * 1000
}
