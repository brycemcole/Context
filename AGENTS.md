## Ship UI that helps the user

Apply these rules to new screens and to existing UI you touch. Use [LLM UI Smells](https://gist.github.com/birep/bb865b2799d3f86d55fde62d7911afbb) as an audit reference, not a replacement for the app's design system.

- Give each visible element a job: clarify the task, show real state, establish hierarchy, or make an action easier. Remove decorative overlines, fake terminal labels, redundant subtitles, always-on status chips, and punctuation used as iconography. Keep real badges, selected filters, errors, and actionable progress.
- Use the app's existing typography, palette, icons, spacing, and native controls. Prefer headings, whitespace, and dividers to card stacks; don't invent a new gradient, glow, blur, or accent just to fill space. Keep intentional native materials, artwork and brand expression.
- Write labels in the user's vocabulary. State the action or consequence, not the stack, model, internal status enum, or project brief. Keep privacy promises, destructive-action warnings, and setup details when they help someone decide or recover. Put deeper diagnostics behind a deliberate action.
- Animate only when it gives feedback, shows a real transition, or preserves spatial context. No perpetual pulsing on static UI, staged loading, or delays for effect. Respect reduced motion, accessibility labels, contrast, text scaling, and keyboard or remote focus as applicable.
- Before shipping, inspect the affected screen with real or representative content in normal, empty/loading, and failure states as applicable. Verify the primary action is obvious and feedback is truthful; check narrow widths, larger text, and dark/light appearance where relevant. Report what was visually verified versus build-checked only.

**Context focus:** In Sakura, show the archive or document first. Keep applied filters and real folder navigation obvious; avoid putting metadata in pills or narrating routine fetching. Distinguish a cached copy from a failed download and keep the recovery action.
