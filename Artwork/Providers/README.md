# Artwork and attribution

Vigil's flame app icon (`scripts/generate-icon.swift`) and ticket glyph are original
artwork covered by the repository MIT license. Provider logos are third-party artwork;
they are not relicensed under MIT. Names and marks belong to their respective owners.
Vigil is independent and does not claim endorsement.

- **OpenAI:** sourced from [homarr-labs/dashboard-icons](https://github.com/homarr-labs/dashboard-icons)
  via [Dashboard Icons](https://dashboardicons.com/icons/openai).
  The collection is Apache-2.0; see `LICENSE-dashboard-icons`.
  SHA-256: `8a6030406f34ee761c3d60dd95cc49af8c3ca1c9f45b61a3d8648d60c91cba62`.
  [OpenAI brand guidelines](https://openai.com/brand/) govern trademark use.
- **Claude Spark (Clay):** sourced from [Anthropic's official press kit](https://www.anthropic.com/press-kit),
  `Anthropic media resources/Anthropic logos/Claude logos/3 Claude Spark/SVG/Claude Spark - Clay.svg`.
  SHA-256: `6d53db4be375e899c937c26cf16684a80d6e869b1928d72b37748bef2560e219`.
  [Anthropic's trademark guidelines](https://www.anthropic.com/legal/trademark-guidelines)
  require prior approval. Specific permission for this public distribution has not been established.
- **Antigravity:** full-color [Google press SVG](https://antigravity.google/assets/image/brand/antigravity-icon__full-color.svg)
  from the [Antigravity press page](https://antigravity.google/press).
  SHA-256: `d775965ea1f8060538c15f758a3e22487317211fcb6051333b5e023f35aa726f`.
  No artwork license was supplied with it. Specific permission for this public distribution
  has not been established.
- **Devin:** `Devin_Symbol.svg` from the [Devin brand page](https://devin.ai/brand).
  SHA-256: `b08ae47766711db160bcb2fd3f8cf16a4d874b074a5d0af9ff78cc6e1210142f`.
  No artwork license was supplied with it. Specific permission for this public distribution
  has not been established.

`ProviderArtwork.swift` embeds these SVGs. Runtime template rendering uses monochrome
marks in the menu bar. The panel uses the Clay Claude mark and full-color
Antigravity mark. No runtime asset download is needed.
README images render current views offscreen with synthetic data, not live accounts.
