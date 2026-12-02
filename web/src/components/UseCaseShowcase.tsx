import Link from "next/link";

const jobs: {
  category: string;
  tone: "rose" | "sky" | "amber" | "sage" | "violet" | "teal";
  title: string;
  body: string;
  href: string;
}[] = [
  {
    category: "Meetings",
    tone: "rose",
    title: "Capture calls without scribbling notes",
    body: "Record online calls on Mac or in-the-room chats from your iPhone, recognise speakers locally, and turn promises into Inbox items.",
    href: "/docs/meetings/",
  },
  {
    category: "Voice",
    tone: "sky",
    title: "Talk hands-free, anywhere",
    body: "Dictate into any app, hear spoken replies, or press your iPhone Action button to call on your pet without unlocking your phone.",
    href: "/docs/voice/",
  },
  {
    category: "Screen help",
    tone: "amber",
    title: "Point at anything on screen and ask",
    body: "Press ⇧⌥⌘G to ask about your front window, or drag around a chart, email or form with no copy-pasting.",
    href: "/docs/screen/",
  },
  {
    category: "Dashboards",
    tone: "sage",
    title: "Ask for a mini app in plain English",
    body: "Say “build a board of what needs me today” and your pet creates a native sidebar view with its own saved data and buttons.",
    href: "/docs/dashboards/",
  },
  {
    category: "On the go",
    tone: "violet",
    title: "Summon your pet from iPhone or Telegram",
    body: "Check your Inbox, answer approvals, or hand off a task away from your desk over your own Wi-Fi or Tailscale.",
    href: "/docs/iphone/",
  },
  {
    category: "Wellbeing",
    tone: "teal",
    title: "Breaks that respect your focus",
    body: "Water, stretch and eye breaks counted only while you're actually at the keyboard, and your pet drinks along with you.",
    href: "/docs/automations/",
  },
];

export function UseCaseShowcase() {
  return (
    <div className="usecase-grid">
      {jobs.map((job) => (
        <Link key={job.title} href={job.href} className={`usecase-card is-${job.tone}`}>
          <span className="usecase-cat">{job.category}</span>
          <h3>{job.title}</h3>
          <p>{job.body}</p>
          <span className="usecase-arrow" aria-hidden="true">
            Learn more
          </span>
        </Link>
      ))}
    </div>
  );
}
