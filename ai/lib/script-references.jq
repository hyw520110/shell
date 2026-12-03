# 提取执行字段里的脚本路径，不执行命令，不拆散带空格的引号路径。
[.install, .update, .commands, .config.operations, .post_install, .post_uninstall, .status_check]
| .. | strings
| select(test("^[[:space:]]*(echo|printf)[[:space:]]") | not)
| match("(?:^|[[:space:];&|])(?:bash|sh|zsh)[[:space:]]+(?:\"([^\"]+[.]sh)\"|'([^']+[.]sh)'|([^[:space:];&|]+[.]sh))"; "g")
| [.captures[].string | select(. != null)][0]
