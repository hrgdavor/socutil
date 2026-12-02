# Vendored browser demo assets

The `/xterm` demo is self-contained; these files are served by the embedded UI rather than loaded from a CDN.

| file                     | package            | version | license               |
| ------------------------ | ------------------ | ------- | --------------------- |
| `xterm.mjs`, `xterm.css` | `@xterm/xterm`     | 6.0.0   | MIT (`LICENSE.xterm`) |
| `addon-fit.mjs`          | `@xterm/addon-fit` | 0.11.0  | MIT (`LICENSE.xterm`) |
| `jsx6.mjs`               | `@jsx6/jsx6`       | 1.19.1  | MIT (`LICENSE.jsx6`)  |

Sources:

- https://www.npmjs.com/package/@xterm/xterm
- https://www.npmjs.com/package/@xterm/addon-fit
- https://www.npmjs.com/package/@jsx6/jsx6

`xterm.mjs` and `addon-fit.mjs` are the published ESM builds; `jsx6.mjs` is the published
`esm/index.js` bundle. They are unmodified.

## Pinned bytes

The vendored bytes are pinned by SHA-256 in `src/stability_test.zig`, and `.gitattributes` forces LF
so the hashes are stable across checkouts. Update the hashes and this file together when upgrading.

| file            | SHA-256                                                            |
| --------------- | ------------------------------------------------------------------ |
| `xterm.mjs`     | `b336ec65a086c056d4804b3d4c2347da5663d3f23c3f25be866467bd8857ad59` |
| `xterm.css`     | `854a7c0fb70e8b1a083c16797ab827299fb18744f5ad34f227b48337e33293c6` |
| `addon-fit.mjs` | `2d87e1bddc73be9111de8beee5370c3bb7aac9c94e18e6f245f02ca741ef1769` |
| `jsx6.mjs`      | `db3dfbe291d45c1f96e903dc81cbff0cb8c31f369d0d1b7818483a4bd90b9676` |
