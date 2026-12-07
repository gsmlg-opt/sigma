/**
 * Pure `@file` completion helpers for the Sigma session composer.
 * Preserves spaces and Unicode characters in explicit relative path references.
 */

const FILE_TOKEN_RE = /(?:^|[\s(\[{])@(?:("([^"\r\n]*))|([^\s@"'()\[\]{}]*))$/

export function extractFileQuery(value) {
  if (typeof value !== "string" || value.trimStart().startsWith("/")) return null
  const match = FILE_TOKEN_RE.exec(value)
  if (!match) return null
  const query = match[2] !== undefined ? match[2] : (match[3] ?? "")
  const tokenStart = match.index + (match[0].indexOf("@"))
  return { query, start: tokenStart, end: value.length }
}

export function formatFileReference(path) {
  if (typeof path !== "string" || !path) return ""
  if (/[\s"']/.test(path)) {
    return `@"${path.replace(/"/g, '\\"')}"`
  }
  return `@${path}`
}

export function insertFileCandidate(value, candidate) {
  const path = typeof candidate === "string" ? candidate : candidate?.path
  if (typeof value !== "string" || typeof path !== "string" || !path) return value
  const active = extractFileQuery(value)
  if (!active) return value
  const prefix = value.slice(0, active.start)
  return `${prefix}${formatFileReference(path)} `
}

export function formatFileCompletionItems(candidates) {
  if (!Array.isArray(candidates)) return []
  const nameCounts = new Map()
  for (const item of candidates) {
    if (!item?.path) continue
    const name = item.name || item.path.split("/").at(-1) || item.path
    nameCounts.set(name, (nameCounts.get(name) || 0) + 1)
  }
  return candidates
    .filter((item) => typeof item?.path === "string" && item.path.length > 0)
    .map((item) => {
      const name = item.name || item.path.split("/").at(-1) || item.path
      const duplicate = (nameCounts.get(name) || 0) > 1
      return {
        id: `file:${item.path}`,
        kind: "file",
        path: item.path,
        label: duplicate ? item.path : name,
        description: duplicate ? (item.dir || "Workspace root") : item.path
      }
    })
}
