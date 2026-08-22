.PHONY: dev new

dev:
	hugo server --buildDrafts

new:
	@read -p "Post slug: " slug; \
	hugo new content/posts/$$slug/index.md
