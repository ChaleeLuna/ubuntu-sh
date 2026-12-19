# Web dashboard: iOS 27 style redesign

## Intent
The read-only web dashboard (`web/`) works, but looks flat and its sections blur
together. The owner checks the server from a phone, often, and wants it to feel
like a 2026 app: the look of iOS 27, pastel colours, clear edges, and data that
refreshes by itself every 5 seconds on every page. UX and UI matter most.

## Goals
- iOS 27 look: large titles, rounded surfaces, system font, floating tab bar on
  phones, sidebar on computers.
- Pastel palette (light) with a matching dark mode.
- Clear edges: every surface has a visible 1px border; sections never blur into
  the background.
- Transparent surfaces (semi-opaque white over a soft pastel background). No
  blur / frosted glass: the owner asked for plain transparency.
- Every page fetches new data every 5 seconds (paused while the tab is hidden).
- Each section shows how fresh its data is ("2 s ago").

## Non-goals
- No new data or pages; same seven pages and the same tables as today.
- No changes to sign-in, sessions or security headers.

## Anti-goals
- Loading anything from outside the server (fonts, CDNs): the CSP stays `'self'`.
- A refresh that resets what the reader is doing (typing in a filter, scroll
  position, chosen tab, open container log).
- Making the server busier than needed.

## Constraints
- Vanilla JS and CSS, no build step, no libraries; files stay in `web/` and are
  embedded by `web/build.sh`.
- CSP forbids inline styles and scripts: widths and colours are set through
  the CSSOM or classes.
- Must read well at 390 px wide and on a 1366 px desktop.

## Approaches
1. **Restyle the existing vanilla page** (picked). New CSS, iOS-like components
   built by hand in `app.js` (SVG rings, inset grouped lists, segmented control,
   floating tab bar). No dependencies, CSP unchanged, small files.
2. A framework (Preact) bundled into the repo: tidier code for future growth,
   but adds a build step and changes nothing the owner sees.
3. An iOS UI kit (Framework7 / Ionic): ready components, but hundreds of KB,
   generic "demo app" look, hard to make pastel.
The owner described outcomes and left the how to us; approach 1 gives the look
without new risk.

## Decided
- Data freshness (owner picked "B"): the page polls every 5 s everywhere.
  The collector keeps system values every 5 s and containers and processes every
  5 s (was 10 s); security, logs, websites, ports and problems every 15 s (was 30 s);
  maintenance (updates, backups) stays every 5 minutes. Each section shows its own
  "updated … ago" from the `generated` time in its JSON.

## Design (builder's calls, stated so they can be corrected)
- Background: a fixed, soft pastel gradient (sky, lavender, peach). Surfaces:
  white at ~72% opacity, radius 20 px for cards and 12 px for controls, border
  1px of a darker tint of the surface. Dark mode: deep blue-violet background,
  surfaces white at ~6%, brighter borders.
- Colours by meaning: CPU blue, memory violet, disk mint, swap peach; status
  green / amber / coral in pastel tones with darker text for contrast (WCAG AA).
- Type: system font stack (SF on Apple devices), Large Title 34 px bold on
  phones, 28 px section titles, tabular numbers for values.
- Overview: four ring widgets (SVG circle with the value in the middle), a facts
  row as small pills, problems as an inset grouped list, containers and websites
  as lists with status dots.
- Tables: on phones, rows become inset grouped list cells (main value in bold,
  the rest as secondary lines); on computers, a bordered table inside a card.
  Filter: rounded search field plus a segmented control or a menu for the value
  filter.
- Sub-sections (Security, Logs, System): a scrollable segmented control.
- Navigation: floating pill tab bar at the bottom on phones (icons + labels,
  safe-area aware); sidebar with rounded selected item on computers.
- Header: host name, live dot, and an "updated 2 s ago" chip; sign out in a
  menu at the top right.
- Refresh: re-render only the data parts; keep filter text, focus, scroll, tab
  and selected container; numbers in rings animate smoothly, respecting
  reduced motion.
- Login: centered card on the pastel background, same components.

## Left to the builder
Exact tints, spacing scale, icon drawings, and how components are split inside
`app.js`.
