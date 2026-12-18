# Shared rule HTML parser

htmlParser.js and jsonpathplus.min.js were copied from hjdhnx/drpy3 commit
c31d4d5d97d5b31c363ac1399a2b9f243bf73b51, cli/ directory (MIT; see LICENSE).
The parser itself was ported upstream from drpy-node. The sole local parser
change selects cheerio/slim to keep Node HTTP/stream dependencies out of the app.

Source: https://github.com/hjdhnx/drpy3/tree/c31d4d5d97d5b31c363ac1399a2b9f243bf73b51/cli

Rebuild with npm ci && npm run build in tool/script_host. The generated Dart
string is used by both Flutter and headless Dart diagnostics, with no asset
path or Flutter service dependency in the engine. DEPENDENCY_LICENSES.md records
the bundled npm components. Node/npm are build tools only.

The application loads the configuration's original drpy2 framework, core and
rule over HTTP at runtime. It does not embed drpy3 Runtime or require a drpy3
rewrite of each rule. These downloaded scripts have their own upstream terms.
