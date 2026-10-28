/**
 * @type {import("lint-staged").Configuration}
 */
module.exports = {
  "*.{cjs,js,json,md,mjs,yaml,yml}": "prettier --cache --write",
  "*.sol": ["bun script/js/solhint-write.js", "forge fmt"],
};
