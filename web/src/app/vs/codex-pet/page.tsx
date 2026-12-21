import type { Metadata } from "next";
import { VsPage, type VsFaq, type VsRow } from "@/components/VsPage";

export const metadata: Metadata = {
  title: "ironpet vs Codex Pet",
  description:
    "Bring your Codex Pet sprites to Claude Code, Cursor, Codex, and Gemini CLI, with Allow / Deny approvals on Mac, iPhone, and Apple Watch.",
};

const rows: VsRow[] = [
  {
    aspect: "Supported coding agents",
    ironpet: {
      tone: "yes",
      headline: "Every major coding agent",
      detail: "Watches and chats with Claude Code, Cursor, Codex, Gemini CLI, GitHub Copilot, Pi, and OpenCode.",
    },
    other: {
      tone: "no",
      headline: "Codex only",
      detail: "Built for OpenAI Codex sessions and tied to the Codex desktop experience.",
    },
  },
  {
    aspect: "Pet sprites & customization",
    ironpet: {
      tone: "yes",
      headline: "6 bundled pets + Codex Pet import",
      detail: "Drop in .codex-pet.zip or ~/.codex/pets folders to reuse your Codex pets across all agents, or ask your pet to draw a new one.",
    },
    other: {
      tone: "partial",
      headline: "Codex Pet sprites",
      detail: "Uses the open Codex pet sprite format inside Codex.",
    },
  },
  {
    aspect: "Approvals & chat",
    ironpet: {
      tone: "yes",
      headline: "Interactive Allow / Deny + ACP chat",
      detail: "Approve edits and shell commands right beside your pet, or open a project chat with ⌥⌘G.",
    },
    other: {
      tone: "partial",
      headline: "Status & notification badge",
      detail: "Shows when Codex is working or waiting, then hands you back to the host app.",
    },
  },
  {
    aspect: "iPhone & Apple Watch",
    ironpet: {
      tone: "yes",
      headline: "Native iPhone & Watch companion",
      detail: "Approve agent commands, use voice mode, record meetings, and check your Inbox over Wi-Fi or Tailscale.",
    },
    other: {
      tone: "no",
      headline: "Desktop only",
      detail: "No iPhone or Apple Watch companion for remote approvals or Lock Screen updates.",
    },
  },
  {
    aspect: "Meetings, memory & voice",
    ironpet: {
      tone: "yes",
      headline: "Full local daily companion",
      detail: "On-device meeting recording with speaker diarization, editable Memory pages, quick replies (⌃⌥R), and screen help.",
    },
    other: {
      tone: "no",
      headline: "Status renderer only",
      detail: "No local Memory vault, meeting notes, voice chat, or cross-app writing assistant.",
    },
  },
  {
    aspect: "License & privacy",
    ironpet: {
      tone: "yes",
      headline: "Free, MIT open source, 100% local",
      detail: "Notarized macOS app with zero telemetry and zero ironpet cloud servers.",
    },
    other: {
      tone: "partial",
      headline: "Closed app, open sprites",
      detail: "The Codex desktop app is closed source; its sprite format works natively in ironpet.",
    },
  },
];

const faq: VsFaq[] = [
  {
    q: "Can I import my existing Codex Pet into ironpet?",
    a: "Yes. Drop your .codex-pet.zip file or point ironpet at your ~/.codex/pets folder in Settings to use the exact same character with Claude Code, Cursor, Codex, and Gemini CLI.",
  },
  {
    q: "Do I need OpenAI Codex installed to use ironpet?",
    a: "No. ironpet works with Claude Code, Cursor, Codex, Gemini CLI, GitHub Copilot, Pi, a Claude or ChatGPT sign-in, or your own API key.",
  },
  {
    q: "Can I run more than one pet at the same time?",
    a: "Yes. You can spawn multiple pets on your desktop, each running its own chat and showing its own approval cards.",
  },
];

export default function VsCodexPetPage() {
  return (
    <VsPage
      title="ironpet vs Codex Pet"
      intro="Codex Pet made desktop coding companions fun, but locked them to a single tool. ironpet imports your Codex Pet sprites directly and turns your companion into a full local command center for Claude Code, Cursor, Codex, and Gemini CLI on Mac, iPhone, and Apple Watch."
      otherName="Codex Pet"
      otherPill="Status pet"
      otherPillTone="muted"
      otherSub="Codex desktop companion"
      rows={rows}
      pickIronpet={[
        "You switch between Claude Code, Cursor, Codex, and Gemini CLI and want one companion for all of them.",
        "You want interactive Allow / Deny approvals on your Mac, iPhone, and Apple Watch.",
        "You want to reuse your existing Codex Pet sprites while adding local meeting notes, Memory, voice, and screen help.",
      ]}
      pickOther={[
        "You only use OpenAI Codex on desktop and only want a lightweight status animation.",
      ]}
      extraTitle="Bring your Codex Pet in seconds"
      extraBody="Already have a favorite character in ~/.codex/pets or a .codex-pet.zip archive? Import it in ironpet Settings and use it immediately across every supported coding agent, with no conversion step."
      faq={faq}
      crossLink={{ href: "/vs/openai-skydive/", label: "ironpet vs OpenAI Skydive" }}
    />
  );
}
