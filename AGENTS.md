## Homebrew release checklist

Update `guerrerocarlos/homebrew-tap` immediately after every stable GitHub release. The tap has no scheduled update.

1. Confirm the latest stable release has the versioned ARM64 archive and `SHA256SUMS.txt`.
2. Run `gh workflow run releases.yml --repo guerrerocarlos/homebrew-tap -f project=iphone-photo-backup`.
3. Wait for that workflow run to succeed. Check `Formula/iphone-photo-backup.rb` on the tap’s remote `main` branch against the latest stable release tag without its leading `v`.
4. Only mark the release complete when the versions match. If the workflow fails or the tap is behind, investigate, fix the cause and retry. Report any unresolved blocker with the run URL and both versions.
