import { useState } from "react";
import {
  Button,
  Glass,
  SegmentedControl,
  Switch,
  Toolbar,
} from "glisse";

const backdrop = {
  position: "fixed",
  inset: 0,
  zIndex: -1,
  pointerEvents: "none",
  background: [
    "radial-gradient(52% 38% at 12% -6%, rgb(139 108 255 / 0.34), transparent 68%)",
    "radial-gradient(46% 34% at 88% 4%, rgb(86 156 255 / 0.22), transparent 70%)",
    "radial-gradient(40% 32% at 78% 82%, rgb(255 120 180 / 0.12), transparent 72%)",
    "radial-gradient(36% 30% at 8% 92%, rgb(63 214 143 / 0.1), transparent 74%)",
    "#000",
  ].join(","),
} as const;

function Card({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <Glass
      variant="regular"
      style={{ borderRadius: 18, padding: 18, display: "grid", gap: 12 }}
    >
      <h2 style={{ margin: 0, fontSize: 14, letterSpacing: "-0.01em" }}>{title}</h2>
      {children}
    </Glass>
  );
}

function Gauge() {
  const pct = 0.64;
  const r = 52;
  const c = 2 * Math.PI * r;
  return (
    <div style={{ position: "relative", width: 168, height: 168, margin: "0 auto" }}>
      <svg viewBox="0 0 168 168" style={{ width: "100%", height: "100%", transform: "rotate(-90deg)" }}>
        <circle cx="84" cy="84" r={r} fill="none" stroke="rgb(255 255 255 / 0.08)" strokeWidth="11" />
        <circle
          cx="84"
          cy="84"
          r={r}
          fill="none"
          stroke="var(--lg-fill)"
          strokeWidth="11"
          strokeLinecap="round"
          strokeDasharray={c}
          strokeDashoffset={c * (1 - pct)}
          style={{ filter: "drop-shadow(0 0 10px rgb(139 108 255 / 0.55))" }}
        />
      </svg>
      <div
        style={{
          position: "absolute",
          inset: 0,
          display: "grid",
          placeContent: "center",
          textAlign: "center",
          gap: 2,
        }}
      >
        <strong style={{ fontSize: 30, letterSpacing: "-0.03em" }}>{Math.round(pct * 100)}%</strong>
        <span style={{ fontSize: 11, color: "var(--lg-muted)" }}>Unified memory</span>
      </div>
    </div>
  );
}

export default function App() {
  const [wifi, setWifi] = useState(true);
  const [patrol, setPatrol] = useState(false);
  const [brief, setBrief] = useState("08:00");

  return (
    <>
      <div data-glisse-backdrop="" style={backdrop} />
      <main style={{ maxWidth: 1040, margin: "0 auto", padding: "32px 20px 80px", display: "grid", gap: 18 }}>
        <Toolbar
          aria-label="Console"
          items={[[
            { label: "Hardware", onSelect: () => {} },
            { label: "Pairing", onSelect: () => {} },
            { label: "Assistant", onSelect: () => {} },
          ]]}
        />

        <div style={{ display: "grid", gap: 18, gridTemplateColumns: "repeat(auto-fit, minmax(280px, 1fr))" }}>
          <Card title="Unified memory">
            <Gauge />
            <div style={{ display: "grid", gap: 8, gridTemplateColumns: "1fr 1fr" }}>
              <div style={{ fontSize: 12, color: "var(--lg-muted)" }}>Apple M4 Pro</div>
              <div style={{ fontSize: 12, color: "var(--lg-muted)", textAlign: "end" }}>24 GB · LPDDR5</div>
            </div>
          </Card>

          <Card title="Assistant switches">
            <div style={{ display: "grid", gap: 4 }}>
              <div className="lab-row">
                <span>Daily briefing</span>
                <Switch aria-label="Daily briefing" checked={brief === "08:00"} onCheckedChange={() => setBrief("08:00")} />
              </div>
              <div className="lab-row">
                <span>Read-only mail sort</span>
                <Switch aria-label="Read-only mail sort" checked={wifi} onCheckedChange={setWifi} />
              </div>
              <div className="lab-row">
                <span>Home patrol</span>
                <Switch aria-label="Home patrol" checked={patrol} onCheckedChange={setPatrol} />
              </div>
              <div className="lab-row">
                <span>LAN Discover subscription</span>
                <Switch aria-label="LAN Discover subscription" defaultChecked />
              </div>
            </div>
            <SegmentedControl
              aria-label="Briefing preset"
              style={{ justifySelf: "start" }}
              items={[
                { value: "07:00", label: "07:00" },
                { value: "08:00", label: "08:00" },
                { value: "09:00", label: "09:00" },
              ]}
              value={brief}
              onValueChange={setBrief}
            />
            <div style={{ fontSize: 11, color: "var(--lg-muted)" }}>Briefing starts at {brief} local time.</div>
          </Card>
        </div>

        <div style={{ display: "grid", gap: 18, gridTemplateColumns: "repeat(auto-fit, minmax(280px, 1fr))" }}>
          <Card title="Buttons">
            <div style={{ display: "flex", flexWrap: "wrap", gap: 10 }}>
              <Button variant="filled">Save</Button>
              <Button>Revert</Button>
              <Button loading>Saving</Button>
              <Button destructive>Revoke</Button>
            </div>
            <div style={{ display: "flex", flexWrap: "wrap", gap: 10 }}>
              <Button size="sm">Small</Button>
              <Button size="sm" loading>Busy</Button>
              <Button size="sm" aria-label="Add">+</Button>
            </div>
          </Card>

          <Card title="Materials">
            <div style={{ display: "grid", gap: 10 }}>
              <Glass variant="clear" style={{ borderRadius: 999, padding: "8px 14px" }}>
                <strong>clear · over the wallpaper</strong>
              </Glass>
              <Glass tint="var(--lg-fill)" style={{ borderRadius: 12, padding: "8px 14px" }}>
                tint · accent
              </Glass>
              <Glass
                variant="regular"
                interactive
                role="button"
                tabIndex={0}
                style={{ borderRadius: 12, padding: "8px 14px" }}
              >
                interactive regular
              </Glass>
            </div>
          </Card>
        </div>

        <div style={{ fontSize: 11, color: "var(--lg-muted)", textAlign: "center" }}>
          Material lab for the embedded console · glisse 1.0.2 · MIT
        </div>
      </main>
    </>
  );
}
