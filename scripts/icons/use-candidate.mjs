import { existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, readlinkSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..")
const gitDir = resolve(root, execFileSync("git", ["-C", root, "rev-parse", "--git-dir"], { encoding: "utf8" }).trim())
const stateFile = join(gitDir, "duskmoon-icons-candidate.json")
const config = JSON.parse(readFileSync(join(root, "scripts/icons/pilot.json"), "utf8"))
const args = process.argv.slice(2)
const mode = args.find(arg => arg.startsWith("--")) ?? "--check"
if (!["--check", "--link", "--restore"].includes(mode)) throw new Error("Use --check, --link or --restore")
const present = path => { try { return !!lstatSync(path) } catch (error) { if (error.code === "ENOENT") return false; throw error } }

function restore() {
  if (!existsSync(stateFile)) return
  const state = JSON.parse(readFileSync(stateFile, "utf8"))
  for (const entry of state.links) {
    if (present(entry.destination) && (!lstatSync(entry.destination).isSymbolicLink() || resolve(dirname(entry.destination), readlinkSync(entry.destination)) !== entry.source)) {
      throw new Error("Candidate link was changed; preserving it: " + entry.destination)
    }
  }
  for (const entry of [...state.links].reverse()) {
    if (present(entry.destination)) rmSync(entry.destination)
    if (entry.backup && present(entry.backup)) renameSync(entry.backup, entry.destination)
  }
  rmSync(stateFile)
}
if (mode === "--restore") {
  restore()
  console.log("Restored package locations; unset DUSKMOON_WEB_PATH before using published dependencies.")
} else {
  const argument = args.find(arg => !arg.startsWith("--")) ?? process.env.DUSKMOON_WEB_PATH
  if (!argument) throw new Error("Pass the absolute duskmoon-web checkout path")
  const source = resolve(argument)
  const sourcePackage = JSON.parse(readFileSync(join(source, "package.json"), "utf8"))
  const phoenix = join(source, "phoenix/apps/duskmoon_phoenix")
  for (const path of ["lib/duskmoon_phoenix/component/icon/original.ex", "lib/duskmoon_phoenix/generated/icons.ex"]) {
    if (!existsSync(join(phoenix, path))) throw new Error("Build/sync original icons in duskmoon-web first: " + path)
  }
  function expand(pattern) {
    return pattern.split("/").reduce((paths, segment) => paths.flatMap(path =>
      segment === "*" ? readdirSync(path, { withFileTypes: true }).filter(entry => entry.isDirectory()).map(entry => join(path, entry.name)) : [join(path, segment)]
    ), [source]).filter(path => existsSync(join(path, "package.json")))
  }
  const candidates = new Map(sourcePackage.workspaces.flatMap(expand).map(path => {
    const manifest = JSON.parse(readFileSync(join(path, "package.json"), "utf8"))
    return [manifest.name, { path, manifest }]
  }))
  const isDuskmoon = name => name === "duskmoon_phoenix" || name.startsWith("@duskmoon-dev/")
  const packageRoots = ["", ...config.packageRoots]
  const requested = new Set(["@duskmoon-dev/icons", "duskmoon_phoenix"])
  for (const path of packageRoots) {
    const manifest = JSON.parse(readFileSync(join(root, path, "package.json"), "utf8"))
    for (const name of Object.keys({ ...manifest.dependencies, ...manifest.devDependencies })) if (isDuskmoon(name)) requested.add(name)
  }
  for (const name of requested) {
    const entry = candidates.get(name)
    if (!entry) throw new Error("Candidate checkout is missing " + name)
    for (const dependency of Object.keys({ ...entry.manifest.dependencies, ...entry.manifest.peerDependencies })) {
      if (isDuskmoon(dependency)) requested.add(dependency)
    }
  }
  const versions = new Set([...requested].map(name => candidates.get(name).manifest.version))
  if (versions.size !== 1) throw new Error("Candidate Duskmoon packages must share one version")
  const packageLinks = [...requested].sort().map(name => ({ name, source: candidates.get(name).path }))
  // One React instance for the app and the linked candidate avoids duplicate-hook
  // runtimes; no package.json, release pin, or lockfile is rewritten.
  for (const name of ["react", "react-dom", "@types/react", "@types/react-dom", "@types/node"]) {
    const path = join(source, "node_modules", name)
    if (!existsSync(path)) throw new Error("Install the candidate workspace dependencies first: " + name)
    packageLinks.push({ name, source: path })
  }
  const dirty = execFileSync("git", ["-C", source, "status", "--porcelain"], { encoding: "utf8" }).trim().length > 0
  const baseCommit = execFileSync("git", ["-C", source, "rev-parse", "HEAD"], { encoding: "utf8" }).trim()
  const iconLock = join(source, "icons.lock.json")
  const lockHash = existsSync(iconLock) ? createHash("sha256").update(readFileSync(iconLock)).digest("hex") : null
  const metadata = { source, sourceCommit: dirty ? null : baseCommit, checkoutBaseCommit: baseCommit, dirty, version: [...versions][0], iconsLockSha256: lockHash }
  if (mode === "--link") {
    if (existsSync(stateFile)) restore()
    const state = { ...metadata, links: [] }
    writeFileSync(stateFile, JSON.stringify(state, null, 2) + "\n")
    try {
      for (const packageRoot of packageRoots) {
        for (const entry of packageLinks) {
          const destination = join(root, packageRoot, "node_modules", entry.name)
          mkdirSync(dirname(destination), { recursive: true })
          const backup = present(destination) ? join(gitDir, "duskmoon-icons-candidate-backups", String(state.links.length)) : null
          if (backup) {
            if (present(backup)) throw new Error("Previous candidate backup exists: " + backup)
            mkdirSync(dirname(backup), { recursive: true })
            renameSync(destination, backup)
          }
          state.links.push({ destination, source: entry.source, backup })
          writeFileSync(stateFile, JSON.stringify(state, null, 2) + "\n")
          symlinkSync(entry.source, destination, "dir")
        }
      }
    } catch (error) {
      restore()
      throw error
    }
  }
  console.log(JSON.stringify({ mode, ...metadata, packages: packageLinks.map(entry => entry.name), packageRoots }, null, 2))
}
