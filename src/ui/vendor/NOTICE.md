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
