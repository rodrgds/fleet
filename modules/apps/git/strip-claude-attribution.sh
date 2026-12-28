# Remove Claude attribution from the commit message file git passes as $1.
# Agents still write it when a task prompt tells them to, whatever their
# settings and instructions say.
sed --in-place --regexp-extended \
  --expression '/^co-authored-by:.*<[^>]*@anthropic\.com>[[:space:]]*$/Id' \
  --expression '/^claude-session:/Id' \
  --expression '/^[^[:alnum:]]*generated with \[?claude code\b/Id' \
  "$1"
