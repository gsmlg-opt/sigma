import { expect, mock, spyOn, test } from "bun:test"
import { createElement } from "react"
import * as ReactDOM from "react-dom"
import { renderToStaticMarkup } from "react-dom/server"

// Exercise the message renderer registered with the chat bridge.
mock.module("duskmoon_phoenix/react-chat", () => ({
  createDuskmoonReactChat: (options) => options,
  useChatSubmission: () => ({})
}))
const { SigmaReactChat } = await import("./session_chat.js")

test("the session transcript resumes following after scrolling back to the bottom", () => {
  expect(SigmaReactChat.resumeFollowOnScroll).toBe(true)
})

test("memory citations link to the saved tool result and show its provenance", async () => {
  const message = {
    id: "answer", role: "assistant", content: "Recalled procedure.",
    blocks: [
      { type: "tool", id: "read", title: "Read shared memory", status: "success", memoryAnchor: "memory-tool-observed", output: "Run mix test" },
      { type: "text", id: "answer-text", text: "Recalled procedure." }
    ],
    metadata: {
      timestamp: 1000,
      memoryCitations: [{ anchor: "memory-tool-observed", label: "Build procedure", note: "used earlier work", host: "host-a", agent: "codex", recordKind: "procedure", observedAt: "2026-12-16T00:00:00Z", sessionId: "source-session" }],
      unresolvedMemoryCitations: 1
    }
  }
  const markup = renderToStaticMarkup(createElement(SigmaReactChat.renderMessage, { message, admission: {} }))
  const links = []
  const targets = []
  const rewriter = new HTMLRewriter()
    .on('nav[aria-label="Memory sources"] a', { element(el) { links.push(el.getAttribute("href")) } })
    .on("details.sigma-tool", { element(el) { targets.push(el.getAttribute("id")) } })
  await rewriter.transform(new Response(markup)).text()
  expect(links).toEqual(["#memory-tool-observed"])
  expect(targets).toEqual(["memory-tool-observed"])
  expect(markup).toContain("Build procedure")
  expect(markup).toContain("host-a · codex · procedure · 2026-12-16T00:00:00Z · Session source-session")
  expect(markup).toContain("1 memory reference could not be verified from this conversation.")
})

test("unverified memory entries show counted explanations without source links", () => {
  const message = {
    id: "reply", role: "assistant", content: "Recalled procedure.",
    metadata: {
      timestamp: 1000,
      memoryCitations: [],
      unresolvedMemoryCitations: 4,
      unresolvedMemoryCitationReasons: {
        shared_record_not_observed: 2, invalid_note: 1, missing_memory_prefix: 1
      }
    }
  }
  const markup = renderToStaticMarkup(createElement(SigmaReactChat.renderMessage, { message, admission: {} }))
  expect(markup).toContain("4 memory references could not be verified")
  expect(markup).toContain("No successful lookup returned this record in this turn. (2)")
  expect(markup).toContain("The note needs square brackets, as in |note=[…]. (1)")
  expect(markup).toContain("The record ID needs the memory: prefix. (1)")
  expect(markup).not.toContain("shared_record_not_observed")
  expect(markup).not.toContain('href="#memory-')
})

test("Stop targets the turn displayed when the composer was rendered", async () => {
  const previous = globalThis.document
  const send = mock(async () => ({}))
  const portal = spyOn(ReactDOM, "createPortal").mockReturnValue(null)
  globalThis.document = { getElementById: () => ({}) }
  try {
    for (const turnId of ["current", "next"]) {
      renderToStaticMarkup(createElement(SigmaReactChat.Composer, {
        metadata: {}, bridge: { send }, active: true, connected: true, canSubmit: true,
        runtime: { turnId }, state: { conversationId: "session" }
      }))
    }
    for (const [element] of portal.mock.calls) await element.props.onStop()
    expect(send.mock.calls).toEqual([
      ["stop", { target_turn_id: "current" }],
      ["stop", { target_turn_id: "next" }]
    ])
  } finally {
    portal.mockRestore()
    if (previous === undefined) delete globalThis.document
    else globalThis.document = previous
  }
})

for (const [turnStatus, workLabel, detailsLabel] of [
  ["running", "Working… · 1 tool call", "Turn details"],
  ["failed", "Worked · 1 tool call", "Turn failed · details"]
]) {
  test(`the ${turnStatus} turn keeps command output and metrics inside closed disclosures`, async () => {
    const message = {
      id: "assistant", role: "assistant", turnStatus,
      blocks: [
        { type: "tool", id: "call", title: "Ran", detail: "mix test", status: "error", exitCode: 1, output: "test failed\nmore output" },
        { type: "text", id: "answer", text: "The test failed." }
      ],
      metadata: { timestamp: 1000, footerHtml: "<span>Turn metrics</span>" }
    }
    const markup = renderToStaticMarkup(createElement(SigmaReactChat.renderMessage, { message, admission: {} }))
    const labels = {}
    const rewriter = new HTMLRewriter()
    for (const [key, selector] of Object.entries({
      work: "details.chat-work:not([open]) > summary",
      badge: ".chat-work-body > details:not([open]) > summary .chat-tool-status",
      output: ".chat-tool .chat-tool-result pre",
      answer: "[role=article] > .chat-content",
      details: "details.sigma-turn-details:not([open]) > summary",
      metrics: ".sigma-turn-details span"
    })) {
      rewriter.on(selector, { text(chunk) { labels[key] = (labels[key] || "") + chunk.text } })
    }
    await rewriter.transform(new Response(markup)).text()

    expect(labels).toEqual({
      work: workLabel, badge: "exit 1", output: "test failed\nmore output",
      answer: "The test failed.", details: detailsLabel, metrics: "Turn metrics"
    })
    expect(markup.match(/more output/g)).toHaveLength(1)
  })
}

for (const [role, actions, expected] of [
  ["user", [["edit_message", "Edit"], ["fork_at", "Fork"], ["prepare_retry", "Retry"]], ["Copy", "Edit", "Fork", "Retry"]],
  ["assistant", [["fork_at", "Fork"], ["continue_session", "Continue"]], ["Copy", "Fork", "Continue"]]
]) {
  test(`${role} actions are labeled icon buttons in order`, async () => {
    const message = {
      id: "item", role, content: "message", metadata: { timestamp: 1000 },
      actions: actions.map(([id, label]) => ({ id, label }))
    }
    const markup = renderToStaticMarkup(createElement(SigmaReactChat.renderMessage, {
      message, connected: true, admission: {}
    }))
    const labels = []
    const icons = []
    const visibleText = []
    const rewriter = new HTMLRewriter()
      .on(".sigma-message-actions button", {
        element(el) {
          labels.push(el.getAttribute("aria-label"))
          expect(el.getAttribute("title")).toBeTruthy()
        },
        text(chunk) { if (chunk.text.trim()) visibleText.push(chunk.text) }
      })
      .on(".sigma-message-actions button svg[aria-hidden=true] use", {
        element(el) { icons.push(el.getAttribute("href")) }
      })
    await rewriter.transform(new Response(markup)).text()
    expect(labels).toEqual(expected)
    const expectedIcons = role === "user" ? ["copy", "edit", "git-branch", "refresh"] : ["copy", "git-branch", "play"]
    expect(icons).toEqual(expectedIcons.map((name) => `#message-icon-${name}`))
    expect(visibleText).toEqual([])
  })
}

for (const [confirmation, expectedHeading] of [
  ["confirmed", "Confirmed result · Applied"],
  ["failed", "Confirmed result · Failed"],
  ["unconfirmed", "Result unconfirmed"]
]) {
  test(`apply_patch card distinguishes requested patch from ${confirmation} result`, () => {
    const message = {
      id: "patch-msg",
      role: "assistant",
      turnStatus: confirmation === "confirmed" ? "completed" : "failed",
      blocks: [
        {
          type: "tool",
          id: "patch-1",
          name: "apply_patch",
          title: confirmation === "confirmed" ? "Edited" : "Patch unconfirmed",
          detail: "lib/demo.ex",
          status: confirmation === "confirmed" ? "success" : confirmation === "failed" ? "error" : "pending",
          statusLabel: confirmation === "unconfirmed" ? "result unconfirmed" : confirmation,
          patchPreview: {
            requested: [
              {
                action: "update",
                path: "lib/demo.ex",
                moveTo: null,
                additions: 1,
                deletions: 1,
                lines: [
                  { kind: "hunk", text: "@@ -1,1 +1,1 @@" },
                  { kind: "del", text: "-old" },
                  { kind: "add", text: "+new" }
                ]
              }
            ],
            confirmation,
            confirmedFiles: confirmation === "confirmed" ? [{ kind: "update", path: "lib/demo.ex" }] : [],
            confirmedMessage: confirmation === "confirmed"
              ? "Confirmed applied to 1 file(s)."
              : confirmation === "failed"
                ? "hunk mismatch"
                : "Result unconfirmed — requested patch was not confirmed as applied."
          }
        }
      ],
      metadata: { timestamp: 1000 }
    }

    const markup = renderToStaticMarkup(createElement(SigmaReactChat.renderMessage, { message, admission: {} }))
    expect(markup).toContain(`data-patch-confirmation="${confirmation}"`)
    expect(markup).toContain('data-patch-section="requested"')
    expect(markup).toContain("Requested patch")
    expect(markup).toContain("sigma-diff-line-add")
    expect(markup).toContain("sigma-diff-line-del")
    expect(markup).toContain('data-patch-section="confirmed"')
    expect(markup).toContain(expectedHeading)
  })
}
