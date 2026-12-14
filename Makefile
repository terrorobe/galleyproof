WEB_DEPS_STAMP := Web/node_modules/.galley-installed

.PHONY: web extension-test native-test test ci icon app app-smoke install clean

$(WEB_DEPS_STAMP): Web/package.json Web/package-lock.json
	cd Web && npm ci --no-audit --no-fund
	touch $@

web: $(WEB_DEPS_STAMP)
	cd Web && npm run check && npm run build

extension-test: $(WEB_DEPS_STAMP)
	Web/node_modules/.bin/biome check --config-path Web/biome.json PiExtension
	./scripts/check-extension-types.sh
	node --no-warnings --experimental-strip-types --test PiExtension/*.test.ts

native-test: web
	./scripts/test-native.sh

test ci: web extension-test
	cd Web && npm test
	./scripts/test-native.sh $(if $(filter ci,$@),--skip testLocalDesktop)
	swift format lint --recursive Sources Tests scripts/build-icon.swift
	shellcheck scripts/*.sh scripts/galley
	./scripts/test-cli.sh
	python3 -B -m unittest discover -s scripts -p 'test_*.py'

icon:
	swift scripts/build-icon.swift

app: web
	./scripts/build-app.sh $(if $(filter 1,$(EAGER_RESTART)),--eager-restart)

app-smoke: app
	./scripts/smoke-relocated-app.sh

install: app
	./scripts/install.sh

clean:
	rm -rf .build build Web/node_modules Sources/GalleyProof/Resources/Web
