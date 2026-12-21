import type { Metadata } from "next";
import { VsPage, type VsFaq, type VsRow } from "@/components/VsPage";

export const metadata: Metadata = {
  title: "ironpet vs OpenAI Skydive",
  description:
    "Compare ironpet and OpenAI Skydive on price, models, privacy, approvals, and iPhone support. Free, MIT open source, and local on macOS 14+.",
};

const rows: VsRow[] = [
  {
    aspect: "Price",
    ironpet: {
      tone: "yes",
      headline: "$0 forever (MIT)",
      detail: "Connects to the coding agent, Claude/ChatGPT sign-in, or API key you already have. No extra subscription.",
    },
    other: {
      tone: "paid",
      headline: "$100 to $500/mo",
      detail: "Requires ChatGPT Pro ($100, $200, or $500/mo) or a Business Premium seat, with weekly usage limits.",
    },
  },
  {
    aspect: "Where your data lives",
    ironpet: {
      tone: "yes",
      headline: "100% local on your Mac",
      detail: "Chats, Memory pages, meeting transcripts, and Inbox stay in ~/.ironpet as SQLite and Markdown. Zero ironpet servers.",
    },
    other: {
      tone: "no",
      headline: "OpenAI cloud",
      detail: "Streams live screen video and microphone audio to OpenAI; transcripts and action records may be retained.",
    },
  },
  {
    aspect: "Models & coding agents",
    ironpet: {
      tone: "yes",
      headline: "Any model or coding agent",
      detail: "Works with Claude Code, Cursor, Codex, Gemini CLI, GitHub Copilot, Pi, OpenCode, and OpenRouter.",
    },
    other: {
      tone: "no",
      headline: "OpenAI only",
      detail: "Locked to OpenAI GPT-6 models inside the ChatGPT macOS app.",
    },
  },
  {
    aspect: "Platforms & regions",
    ironpet: {
      tone: "yes",
      headline: "macOS 14+, iPhone, Watch, Win, Linux",
      detail: "Notarized macOS app available worldwide with no regional restrictions, plus iPhone and Apple Watch companion.",
    },
    other: {
      tone: "partial",
      headline: "macOS 26+ Mac only",
      detail: "No iPhone or Apple Watch companion; Pro rollout excluded the EU, UK, and Switzerland at launch.",
    },
  },
  {
    aspect: "Safety & approvals",
    ironpet: {
      tone: "yes",
      headline: "Allow / Deny before action",
      detail: "Edits and commands wait for explicit Allow / Deny approval beside your pet or on your iPhone and Watch.",
    },
    other: {
      tone: "partial",
      headline: "Watch & press Stop",
      detail: "Starts clicking and typing while you talk; you watch the cursor and interrupt to stop.",
    },
  },
  {
    aspect: "Daily workflows",
    ironpet: {
      tone: "yes",
      headline: "Agents, meetings, memory, voice",
      detail: "Multi-agent watcher, ACP chat, on-device meeting transcription with speaker diarization, Memory, and quick replies.",
    },
    other: {
      tone: "partial",
      headline: "Live voice & pointer control",
      detail: "Focused on real-time screen streaming and cursor control. No local Memory vault, meeting archive, or agent watcher.",
    },
  },
  {
    aspect: "Source & privacy",
    ironpet: {
      tone: "yes",
      headline: "MIT open source, zero telemetry",
      detail: "Inspect every line on GitHub. Every capability (voice, screen, meetings, desktop control) stays off until enabled.",
    },
    other: {
      tone: "no",
      headline: "Closed source",
      detail: "Proprietary feature bundled inside the ChatGPT macOS app.",
    },
  },
];

const faq: VsFaq[] = [
  {
    q: "Is ironpet affiliated with OpenAI?",
    a: "No. ironpet is an independent, MIT-licensed open-source project. OpenAI and Skydive are trademarks of OpenAI.",
  },
  {
    q: "Do I need a $100/mo ChatGPT Pro plan to use ironpet?",
    a: "No. ironpet is free and connects to Claude Code, Cursor, Codex, Gemini CLI, a Claude or ChatGPT sign-in, or your own Anthropic, OpenAI, or OpenRouter API key.",
  },
  {
    q: "Does ironpet work in the EU, UK, and Switzerland?",
    a: "Yes. ironpet runs locally on your Mac with no ironpet account or regional lock.",
  },
  {
    q: "What leaves my Mac when I use ironpet?",
    a: "Nothing goes to ironpet servers because there are none. Only the prompts, screen snippets, or audio you explicitly send go to the AI model or coding agent you selected. Speech recognition and meeting speaker diarization can run completely on-device.",
  },
];

export default function VsOpenAISkydivePage() {
  return (
    <VsPage
      title="ironpet vs OpenAI Skydive"
      intro="Both bring an AI companion directly onto your Mac desktop. OpenAI Skydive is a closed-source live voice and cursor mode inside ChatGPT Pro ($100 to $500/mo). ironpet is a free, MIT-licensed, notarized app for macOS 14+, iPhone, and Apple Watch that runs your coding agents, keeps local memory and meeting notes, and works with any model."
      otherName="OpenAI Skydive"
      otherPill="Paid"
      otherPillTone="paid"
      otherSub="ChatGPT Pro ($100 to $500/mo) · Cloud"
      rows={rows}
      pickIronpet={[
        "You use Claude Code, Cursor, Codex, or Gemini CLI and want one place to watch and approve sessions.",
        "You want remote Allow / Deny approvals and voice chat from your iPhone or Apple Watch.",
        "You do not want a $100+/mo subscription or regional restrictions.",
        "You want local Markdown memory, on-device meeting transcription, and zero telemetry under the MIT license.",
      ]}
      pickOther={[
        "You already pay for ChatGPT Pro or Business Premium on macOS 26+.",
        "Your main need is real-time streaming pointer control inside the ChatGPT Mac app with zero local setup.",
      ]}
      faq={faq}
      crossLink={{ href: "/vs/codex-pet/", label: "ironpet vs Codex Pet" }}
    />
  );
}
