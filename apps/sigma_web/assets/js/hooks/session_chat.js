import React, { useEffect, useLayoutEffect, useRef, useState } from "react"
import { createPortal } from "react-dom"
import { Chat, ComposerSettings } from "@duskmoon-dev/components/chat"
import { Markdown } from "@duskmoon-dev/components/markdown"
import { Button } from "@duskmoon-dev/components/button"
import { Typography } from "@duskmoon-dev/components/typography"
import { createDuskmoonReactChat, useChatSubmission } from "duskmoon_phoenix/react-chat"
import { encodeImageFiles, validateImageFiles } from "../chat_attachments.js"
import { extractFileQuery, formatFileCompletionItems, insertFileCandidate } from "../file_completion.js"
import { filterSkillCandidates, insertSkillCandidate, searchableRemoteSources, skillCandidateId } from "../skill_completion.js"

const h = React.createElement
const attachmentDrafts = new Map()
const deliveryLabels = { send: "Send", steer: "Steer current turn", follow_up: "Queue for next turn" }
const attachmentErrors = { slash_command: "Images cannot be combined with slash commands.", too_many: "Attach no more than four images.", too_large: "Each image must be at most 5 MiB; total at most 10 MiB.", unsupported_type: "Attach PNG, JPEG, GIF or WebP images." }

function ComposerIcon({ kind }) {
  const paths = {
    folder: "M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2Z",
    laptop: "M4 4h16v13H4ZM2 20h20",
    shield: "m12 3 8 4v5c0 5-8 9-8 9s-8-4-8-9V7ZM12 8v5M12 16h.01"
  }
  return h("svg", {
    width: 18, height: 18, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor",
    strokeWidth: 1.75, strokeLinecap: "round", strokeLinejoin: "round", "aria-hidden": true
  }, h("path", { d: paths[kind] }))
}

function ComposerContext({ metadata, connected, synchronizing, active, label, queue }) {
  const cwd = metadata.cwd
  const project = cwd?.split("/").filter(Boolean).at(-1) || cwd
  return h(Chat.ComposerContext, { "data-session-context": true },
    project && h(Chat.ComposerContextItem, { icon: h(ComposerIcon, { kind: "folder" }), title: cwd }, project),
    h(Chat.ComposerContextItem, { icon: h(ComposerIcon, { kind: "laptop" }) }, "Local"),
    active && h(Chat.ComposerContextItem, { role: "status" }, label),
    queue,
    h(Chat.ComposerContextEnd, null,
      metadata.host && h(Chat.ComposerContextItem, { title: metadata.host }, metadata.host),
      h(Chat.ComposerConnection, {
        state: synchronizing ? "connecting" : connected ? "connected" : "disconnected",
        label: synchronizing ? "Synchronizing" : connected ? "Connected" : "Not connected"
      })))
}

function Settings({ metadata, bridge, conversationId, disabled }) {
  const settings = (metadata.settings || []).filter((setting) => ["model", "effort"].includes(setting.id))
    .map((setting) => {
      if (setting.id !== "model" || setting.choices.some((choice) => choice.value === setting.value)) return setting
      const value = setting.value || ""
      return {
        ...setting, value,
        choices: [{ value, label: "Choose a model", unavailableReason: "Select a configured model." }, ...setting.choices]
      }
    })
    .map((setting) => disabled ? { ...setting, unavailableReason: "Available when the session is connected and idle." } : setting)
  const groups = []
  if (metadata.accessLabel) {
    settings.unshift({
      id: "access", label: "Access", value: metadata.accessLabel,
      choices: [{ value: metadata.accessLabel, label: metadata.accessLabel, description: metadata.accessDescription, tone: "warning" }]
    })
    groups.push({ id: "access", label: "Access", settingIds: ["access"], appearance: "access", icon: h(ComposerIcon, { kind: "shield" }) })
  }
  if (settings.some((setting) => setting.id === "model")) {
    groups.push({ id: "model", label: "Model settings", settingIds: ["model", "effort"], nestedSettingIds: ["model"], appearance: "model" })
  }
  if (!settings.length) return null

  async function onRequest({ requestId, scopeKey, settingId, value, expectedRevision }) {
    try {
      const reply = await bridge.send("setting", { settingId, value, expectedRevision })
      return { requestId, scopeKey, settingId, revision: reply.revision, outcome: "accepted", value: reply.value }
    } catch (error) {
      if (!error.response) throw error
      return { requestId, scopeKey, settingId, revision: expectedRevision, outcome: "rejected", message: error.message }
    }
  }

  return h(ComposerSettings, {
    variant: "menu", groups, settings, scopeKey: conversationId,
    revision: metadata.settings_revision || 0, onRequest, onAcknowledged: () => {}
  })
}

function Attachment({ file, remove, disabled }) {
  const [url, setUrl] = useState(null)
  useEffect(() => {
    const url = URL.createObjectURL(file)
    setUrl(url)
    return () => URL.revokeObjectURL(url)
  }, [file])
  return h("div", { className: "flex items-center gap-2" },
    url && h("img", { src: url, alt: file.name, className: "h-12 w-12 rounded object-contain" }),
    h("span", null, file.name),
    h(Button, { type: "button", appearance: "ghost", disabled, onClick: remove, "aria-label": `Remove ${file.name}` }, "Remove"))
}

function Composer(props) {
  const { metadata, bridge, active, connected, synchronizing, canSubmit } = props
  const key = metadata.draftKey
  const [value, setValue] = useState("")
  const [files, setFiles] = useState([])
  const [remote, setRemote] = useState([])
  const [workspaceFiles, setWorkspaceFiles] = useState([])
  const [error, setError] = useState("")
  const [queuedTurn, setQueuedTurn] = useState(null)
  const turnId = active ? props.runtime.turnId : null
  const slashCommand = value.trimStart().startsWith("/")
  const followUp = Boolean(turnId && queuedTurn === turnId)
  const intent = active && !slashCommand ? (followUp ? "follow_up" : "steer") : "send"
  const sendLabel = slashCommand ? "Run command" : deliveryLabels[intent]
  const { submit, busy, notice } = useChatSubmission(props)
  useEffect(() => {
    if (key) {
      setValue(window.sessionStorage.getItem(key) || "")
      setFiles(attachmentDrafts.get(key) || [])
    }
  }, [key])
  function changeValue(next) {
    setValue(next)
    if (key) {
      if (next) window.sessionStorage.setItem(key, next)
      else window.sessionStorage.removeItem(key)
    }
  }
  function changeFiles(next) {
    setFiles(next)
    if (key) {
      if (next.length) attachmentDrafts.set(key, next)
      else attachmentDrafts.delete(key)
    }
  }
  function addFiles(incoming) {
    const next = [...files, ...incoming]
    const code = validateImageFiles(next)
    if (code) setError(attachmentErrors[code])
    else { setError(""); changeFiles(next) }
  }
  const skillQuery = value.startsWith("/skill ") ? value.slice(7).split(/\s/, 1)[0] : null
  useEffect(() => {
    setRemote([])
    if (skillQuery === null || !metadata.remoteSkillsUrl) return
    const controller = new AbortController()
    const timer = setTimeout(async () => {
      try {
        const pages = await Promise.all(searchableRemoteSources(metadata.remoteSources).map(async (source) => {
          const url = new URL(metadata.remoteSkillsUrl, window.location.origin)
          url.searchParams.set("sourceId", source.sourceId || source.source_id)
          url.searchParams.set("q", skillQuery)
          url.searchParams.set("limit", "50")
          const response = await fetch(url, { signal: controller.signal, headers: { accept: "application/json" } })
          if (!response.ok) return []
          const body = await response.json()
          return (body.items || []).map((item) => ({
            kind: "skill", reference: item.reference, name: item.name, label: item.name,
            description: item.description, source: item.sourceId,
            sourceId: item.sourceId, skillId: item.skillId
          }))
        }))
        if (!controller.signal.aborted) setRemote(pages.flat())
      } catch (error) {
        if (error.name !== "AbortError") setRemote([])
      }
    }, 200)
    return () => { clearTimeout(timer); controller.abort() }
  }, [skillQuery, metadata.remoteSkillsUrl, metadata.remoteSources])
  const fileToken = extractFileQuery(value)
  const fileQuery = fileToken ? fileToken.query : null
  useEffect(() => {
    setWorkspaceFiles([])
    if (fileQuery === null || !metadata.workspaceFilesUrl) return
    const controller = new AbortController()
    const timer = setTimeout(async () => {
      try {
        const url = new URL(metadata.workspaceFilesUrl, window.location.origin)
        url.searchParams.set("q", fileQuery)
        url.searchParams.set("limit", "30")
        const response = await fetch(url, { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) return
        const body = await response.json()
        if (!controller.signal.aborted) {
          setWorkspaceFiles(formatFileCompletionItems(body.items || []))
        }
      } catch (err) {
        if (err.name !== "AbortError") setWorkspaceFiles([])
      }
    }, 100)
    return () => { clearTimeout(timer); controller.abort() }
  }, [fileQuery, metadata.workspaceFilesUrl])

  const commands = metadata.commands || []
  const candidates = fileQuery !== null
    ? workspaceFiles
    : skillQuery !== null
      ? filterSkillCandidates([...commands, ...remote], value)
      : value.startsWith("/") && !/\s/.test(value)
        ? commands.filter((command) => command.value?.toLowerCase().startsWith(value.toLowerCase())) : []
  const candidatesById = new Map(candidates.map((candidate) => [
    candidate.kind === "file" ? candidate.id : candidate.kind === "skill" ? skillCandidateId(candidate) : candidate.value, candidate
  ]))
  const completion = candidatesById.size ? {
    items: Array.from(candidatesById, ([id, candidate]) => ({
      id, label: candidate.label || candidate.name || candidate.value,
      description: candidate.kind === "file"
        ? candidate.description
        : [candidate.description, candidate.source].filter(Boolean).join(" · ")
    })),
    onSelect: (item) => {
      const candidate = candidatesById.get(item.id)
      if (!candidate) return
      if (candidate.kind === "file") {
        changeValue(insertFileCandidate(value, candidate))
      } else {
        changeValue(skillQuery !== null ? insertSkillCandidate(value, candidate) : `${candidate.value} `)
      }
    }
  } : undefined

  const host = document.getElementById("chat-input-area")
  if (!host) return null
  return createPortal(h(Chat.Composer, {
    className: "chat-composer-ghost rounded-3xl sigma-chat-composer",
    context: h(ComposerContext, {
      metadata, connected, synchronizing, active, label: props.runtime.label,
      queue: turnId && !slashCommand && h(Button, {
        type: "button", size: "sm", appearance: "ghost", disabled: busy || !connected || synchronizing,
        "aria-pressed": followUp, onClick: () => setQueuedTurn(followUp ? null : turnId)
      }, "Queue for next turn")
    }),
    id: "prompt-input", value, onValueChange: changeValue,
    attachments: files, onAttachmentsChange: changeFiles, renderAttachment: (file, context) => h(Attachment, { file, ...context }),
    accept: "image/png,image/jpeg,image/gif,image/webp", allowAttachmentOnly: true,
    generating: active, canSubmit: (canSubmit && (!active || Boolean(turnId))) || (slashCommand && connected && !synchronizing), sendLabel, busy,
    disabled: !connected || synchronizing, error: error || notice || undefined,
    completion, minRows: 2, maxRows: 12, compact: true,
    textareaProps: {
      placeholder: active ? sendLabel : "Do anything", "aria-label": "Message",
      onPaste: (event) => {
        const images = Array.from(event.clipboardData.files).filter((file) => file.type.startsWith("image/"))
        if (images.length) { event.preventDefault(); addFiles(images) }
      }
    },
    onDragOver: (event) => {
      if (Array.from(event.dataTransfer.types).includes("Files")) event.preventDefault()
    },
    onDrop: (event) => {
      if (event.dataTransfer.files.length) {
        event.preventDefault()
        if (connected && !synchronizing) addFiles(Array.from(event.dataTransfer.files))
      }
    },
    onStop: () => bridge.send("stop", { target_turn_id: turnId }).catch((error) => setError(error.message)),
    onSubmitError: (error) => setError(error.message),
    onSubmit: async ({ value, files }) => {
      setError("")
      const code = files.length && value.trim().startsWith("/") ? "slash_command" : validateImageFiles(files)
      if (code) {
        setError(attachmentErrors[code])
        return false
      }
      const result = await encodeImageFiles(files)
      if (!result.ok) { setError("Could not read the attached images."); return false }
      const delivery = intent === "steer" ? { intent, target_turn_id: turnId } : { intent }
      try { await submit({ text: value, images: result.images, ...delivery }); return true }
      catch { return false }
    },
    children: h(React.Fragment, null,
      h(Settings, { metadata, bridge, conversationId: props.state.conversationId, disabled: active || !connected || synchronizing }),
      (!connected || synchronizing) && h("span", { role: "status", className: "sr-only" }, "Draft preserved"))
  }), host)
}

// This HTML comes only from Sigma's escaped observability components, never model HTML.
function Metrics({ html, turnStatus }) {
  const ref = useRef(null)
  const opened = useRef(new Set())
  useLayoutEffect(() => {
    ref.current.querySelectorAll("details[id]").forEach((el) => { el.open = opened.current.has(el.id) })
  }, [html])
  const needsAttention = ["failed", "cancelled", "error"].includes(turnStatus)
  return h("details", { className: "sigma-turn-details" },
    h("summary", null, needsAttention ? `Turn ${turnStatus} · details` : "Turn details"),
    h("div", {
      ref, dangerouslySetInnerHTML: { __html: html },
      onToggleCapture: (event) => {
        const el = event.target
        if (!el.id) return
        el.open ? opened.current.add(el.id) : opened.current.delete(el.id)
      }
    }))
}

const RESEND_HINT = "Starts a new turn with this message. Earlier file edits, commands, Git changes, and external requests remain."
// Terminal colour/control sequences are display noise in the transcript.
// eslint-disable-next-line no-control-regex
const ANSI = /\u001b\[[0-9;?]*[A-Za-z]/g
const pre = (key, text) => h("pre", { key, className: "sigma-tool-pre" }, text)

function patchPreviewBlock(preview) {
  const requested = Array.isArray(preview.requested) ? preview.requested : []
  const confirmedFiles = Array.isArray(preview.confirmedFiles) ? preview.confirmedFiles : []
  const confirmation = preview.confirmation || "unconfirmed"
  const confirmationLabel = confirmation === "confirmed" ? "Confirmed result · Applied"
    : confirmation === "failed" ? "Confirmed result · Failed"
      : confirmation === "running" ? "Applying requested patch…"
        : "Result unconfirmed"

  return h("div", { className: "sigma-patch-preview", "data-patch-confirmation": confirmation },
    h("section", { className: "sigma-patch-section", "data-patch-section": "requested" },
      h("div", { className: "sigma-patch-section-header" },
        h("span", { className: "sigma-patch-section-title" }, "Requested patch"),
        h("span", { className: "sigma-patch-section-meta" }, `${requested.length} file${requested.length === 1 ? "" : "s"}`)),
      requested.length > 0 && requested.map((file, fileIdx) =>
        h("div", { key: `req-${fileIdx}`, className: "sigma-patch-file" },
          h("div", { className: "sigma-patch-file-header" },
            h("span", { className: `sigma-diff-status-pill is-${file.action}` }, file.action),
            h("code", { className: "sigma-patch-file-path" }, file.moveTo ? `${file.path} → ${file.moveTo}` : file.path),
            h("span", { className: "sigma-patch-file-stats" },
              file.additions > 0 && h("span", { className: "sigma-diff-stat-add" }, `+${file.additions}`),
              file.deletions > 0 && h("span", { className: "sigma-diff-stat-del" }, `-${file.deletions}`))),
          file.lines?.length > 0 && h("div", { className: "sigma-patch-lines" },
            ...file.lines.map((line, lineIdx) =>
              h("div", { key: `line-${lineIdx}`, className: `sigma-diff-line sigma-diff-line-${line.kind || "context"}` },
                h("span", { className: "sigma-diff-text" }, line.text))))))),
    h("section", { className: `sigma-patch-section is-${confirmation}`, "data-patch-section": "confirmed" },
      h("div", { className: "sigma-patch-section-header" },
        h("span", { className: "sigma-patch-section-title" }, confirmationLabel)),
      preview.confirmedMessage && h("p", { className: "sigma-patch-confirmed-message" }, preview.confirmedMessage),
      confirmedFiles.length > 0 && h("ul", { className: "sigma-patch-confirmed-files" },
        ...confirmedFiles.map((file, idx) =>
          h("li", { key: `conf-${idx}` },
            h("span", { className: "sigma-patch-confirmed-kind" }, file.kind),
            " ",
            h("code", null, file.destination ? `${file.path} → ${file.destination}` : file.path))))))
}

function toolBlock(tool) {
  const raw = tool.output ?? tool.result
  const output = raw && raw.replace(ANSI, "")
  const exitFailed = tool.exitCode != null && tool.exitCode !== 0
  const state = tool.status === "running" ? "running…"
    : tool.status === "pending" ? tool.statusLabel
      : exitFailed ? `exit ${tool.exitCode}`
        : tool.status === "error" ? "failed" : null
  const hasPatchPreview = Boolean(tool.patchPreview)
  return h(Chat.Tool, { key: `tool:${tool.id}`, id: tool.memoryAnchor, status: exitFailed ? "error" : tool.status, className: "sigma-tool" },
    h(Chat.ToolHeader, null,
      h("span", { className: "sigma-tool-title" }, tool.title || tool.name),
      tool.detail && h("code", { className: "sigma-tool-detail" }, tool.detail),
      state && h(Chat.ToolStatus, null, state)),
    tool.plan?.length > 0 && h("ol", { className: "sigma-plan" }, ...tool.plan.map((item, index) =>
      h("li", { key: index, "data-status": item.status }, item.step))),
    hasPatchPreview && patchPreviewBlock(tool.patchPreview),
    !hasPatchPreview && tool.input && h(Chat.ToolCall, null, pre("input", tool.input)),
    !hasPatchPreview && (Boolean(output) || tool.images?.length > 0) && h(Chat.ToolResult, null,
      output && pre("output", output),
      ...(tool.images || []).map((src, index) => h("img", {
        key: index, src, alt: `${tool.name} result ${index + 1}`, loading: "lazy",
        className: "max-h-96 max-w-full rounded object-contain"
      }))))
}

function renderBlock(block) {
  if (block.type === "tool") return toolBlock(block)
  if (block.type === "reasoning")
    return h(Chat.Reasoning, { key: `reasoning:${block.id}` }, h("summary", null, "Thinking"), block.text)
  return h(Markdown, { key: `text:${block.id}`, markdown: block.text, className: "chat-bubble-content" })
}

// Work (thinking, tool calls and the narration between them) collapses into one
// Chat.Work disclosure; the final answer stays outside it, as Codex shows a turn.
function splitWork(blocks) {
  let last = -1
  blocks.forEach((block, index) => { if (block.type !== "text") last = index })
  return { work: blocks.slice(0, last + 1), answer: blocks.slice(last + 1) }
}

function workSummary(work, running) {
  const tools = work.filter((block) => block.type === "tool").length
  if (!tools) return running ? "Working…" : "Thought"
  return `${running ? "Working…" : "Worked"} · ${tools} tool call${tools === 1 ? "" : "s"}`
}

function Sources({ sources }) {
  return sources?.length > 0 && h("nav", { "aria-label": "Sources", className: "mt-2 text-sm" },
    h("span", null, "Sources"),
    h("ol", { className: "list-inside list-decimal" }, ...sources.map((source) =>
      h("li", { key: source.url }, h(Typography.Link, { href: source.url, target: "_blank", rel: "noopener noreferrer", className: "break-words" }, source.title)))))
}

function revealMemorySource(event, anchor) {
  const target = document.getElementById(anchor)
  if (!target) return
  event.preventDefault()
  let element = target
  while (element) {
    if (element.tagName === "DETAILS") element.open = true
    element = element.parentElement
  }
  target.scrollIntoView({ block: "center", behavior: "smooth" })
  target.querySelector("summary")?.focus({ preventScroll: true })
}

const memoryReferenceReasons = {
  missing_entries: "The citation block has no readable entries.",
  invalid_format: "Use memory:ID or path:line-range followed by |note=[…].",
  missing_memory_prefix: "The record ID needs the memory: prefix.",
  invalid_note: "The note needs square brackets, as in |note=[…].",
  shared_record_not_observed: "No successful lookup returned this record in this turn.",
  local_file_not_observed: "No successful lookup returned this file in this turn.",
  invalid_line_range: "Line numbers must start at 1 or higher and run in ascending order.",
  lines_not_observed: "The cited lines extend beyond the range returned by a single lookup.",
  entry_limit: "Only the first 32 references in each answer are checked."
}

function MemorySources({ citations, unresolved, reasons }) {
  if (!citations?.length && !unresolved) return null
  const explanations = Object.entries(memoryReferenceReasons).filter(([code]) => reasons?.[code] > 0)
  return h("nav", { "aria-label": "Memory sources", className: "mt-2 text-sm" },
    citations?.length > 0 && h("span", null, "Memory sources"),
    citations?.length > 0 && h("ol", { className: "list-inside list-decimal" },
      ...citations.map((source, index) => {
        const provenance = [
          source.host, source.agent, source.recordKind, source.observedAt,
          source.sessionId && `Session ${source.sessionId}`
        ].filter(Boolean).join(" · ")
        return h("li", { key: `${source.anchor}:${index}`, className: "break-words" },
          source.anchor ? h(Typography.Link, {
            href: `#${source.anchor}`, title: source.note, className: "font-medium underline underline-offset-2",
            onClick: (event) => revealMemorySource(event, source.anchor)
          }, source.label) : h("span", null, source.label),
          provenance && h("span", { className: "text-on-surface-variant" }, ` · ${provenance}`))
      })),
    unresolved > 0 && h("div", { role: "status", className: "text-on-surface-variant" },
      h("p", null, `${unresolved} memory reference${unresolved === 1 ? " could" : "s could"} not be verified from this conversation.`),
      explanations.length > 0 && h("ul", { className: "list-inside list-disc" },
        ...explanations.map(([code, description]) => h("li", { key: code },
          description, unresolved > 1 && ` (${reasons[code]})`)))))
}

const actionIcons = {
  copy: "content-copy", edit_message: "pencil-outline", fork_at: "source-branch",
  prepare_retry: "refresh", retry_message: "refresh", continue_session: "play-outline"
}

function MessageTime({ timestamp }) {
  const time = new Date(timestamp)
  return h("time", { dateTime: time.toISOString(), className: "sigma-message-time" },
    time.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hour12: false }))
}

function ActionButton({ action, label, title = label, ...props }) {
  return h(Button, {
    ...props, type: "button", appearance: "ghost", shape: "square", size: "sm",
    title, "aria-label": label
  }, h("svg", { width: 20, height: 20, viewBox: "0 0 24 24", "aria-hidden": true },
    h("use", { href: `#message-icon-${actionIcons[action]}` })))
}

function Actions({ message, bridge, active, connected, synchronizing, admission, setNotice }) {
  const actions = message.actions || []
  async function copy() {
    try {
      const text = message.content || ""
      if (navigator.clipboard) {
        await navigator.clipboard.writeText(text)
      } else {
        // The dev server is also used over plain HTTP on the local network.
        const write = (event) => {
          event.clipboardData.setData("text/plain", text)
          event.preventDefault()
        }
        document.addEventListener("copy", write)
        try {
          if (!document.execCommand("copy")) throw new Error("Copy failed")
        } finally {
          document.removeEventListener("copy", write)
        }
      }
      setNotice("Copied")
    } catch {
      setNotice("Copy failed")
    }
  }

  return h(Chat.Actions, { className: "sigma-message-actions", role: "group", "aria-label": "Message actions" },
    message.role !== "user" && h(MessageTime, { timestamp: message.metadata.timestamp }),
    h(ActionButton, { action: "copy", label: "Copy", onClick: copy }),
    ...actions.map((action) => h(ActionButton, {
      key: action.id, id: action.domId, action: action.id, label: action.label,
      title: action.id === "retry_message" ? `Retry · ${RESEND_HINT}` : action.label,
      disabled: !connected || synchronizing || admission.canSubmit === false || active,
      onClick: () => bridge.send("action", { message_id: action.messageId || message.id, action: action.id }).catch((error) => setNotice(error.message))
    })),
    message.role === "assistant" && !actions.some((action) => action.id === "continue_session") &&
      h(ActionButton, { action: "continue_session", label: "Continue", disabled: true, title: "Continue from the latest reply" }))
}

function Message(props) {
  const { message, targetId, timeline } = props
  const [notice, setNotice] = useState("")
  const metadata = message.metadata || {}
  const images = (metadata.images || []).map((src, index) => h("img", { key: `image:${index}`, src, alt: "Attached image", loading: "lazy", className: "max-h-96 max-w-full rounded object-contain" }))
  const footer = [
    metadata.footerHtml && h(Metrics, { key: "metrics", html: metadata.footerHtml, turnStatus: message.turnStatus }),
    h(Actions, { key: "actions", ...props, setNotice }),
    h("span", { key: "notice", role: "status" }, notice)
  ]

  if (message.role === "user") {
    return h(Chat, { id: targetId, placement: "end", role: "article", className: "sigma-chat-user w-full", "data-message-id": message.id },
      h(Chat.Header, null, message.author, " ", h(MessageTime, { timestamp: metadata.timestamp })),
      h(Chat.Bubble, { color: "secondary", collapsible: true },
        message.content && h(Markdown, { markdown: message.content, className: "chat-bubble-content" }), ...images),
      h(Chat.Footer, null, ...footer))
  }

  const blocks = Array.isArray(message.blocks) && message.blocks.length ? message.blocks
    : message.content ? [{ type: "text", id: "content", text: message.content }] : []
  const { work, answer } = splitWork(blocks)
  const running = message.status === "streaming" || message.turnStatus === "running" ||
    work.some((block) => block.type === "tool" && block.status === "running")
  return h(Chat.Agent, { id: targetId, timeline, role: "article", className: "sigma-chat-agent w-full", "data-message-id": message.id },
    message.role !== "assistant" && h("div", { className: "sigma-message-role" }, message.author),
    work.length > 0 && h(Chat.Work, null,
      h(Chat.WorkSummary, null, workSummary(work, running)),
      h(Chat.WorkBody, null, ...work.map(renderBlock))),
    answer.length > 0 && h(Chat.Content, { streaming: message.status === "streaming" }, ...answer.map(renderBlock)),
    images.length > 0 && h("div", null, ...images),
    h(Sources, { sources: metadata.sources }),
    h(MemorySources, {
      citations: metadata.memoryCitations, unresolved: metadata.unresolvedMemoryCitations,
      reasons: metadata.unresolvedMemoryCitationReasons
    }),
    ...footer)
}

const chat = createDuskmoonReactChat({ Composer, renderMessage: Message, resumeFollowOnScroll: true })
export const SigmaReactChat = {
  ...chat,
  mounted() {
    document.getElementById("chat-input-area")?.replaceChildren()
    chat.mounted.call(this)
  }
}
