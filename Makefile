# make test は重いコマンドの待ち列 (dotfiles の serial-run。既定はこの repo の中で 1 本ずつ。SERIAL_RUN_SCOPE=machine ならマシン全体) に並んでから走る。
# 待ち列の断片は dotfiles のもので、無い機械 (CI・dotfiles を入れていない人) では -include が読み飛ばし、包まずに走る。
# 外すときは SERIAL_RUN_MAKE_DISABLE=1。組み込み方は ~/dotfiles/docs/tools/serial-run.md
-include $(HOME)/dotfiles/make/serial-run.mk

.PHONY: setup-hooks smoke smoke-verbose verify-push lint lint-analyze test-lint-rules build test test-all test-self test-self-all

build:
	swift build

# unit (サーバ不要)。CI の macOS の build-test (.github/workflows/test.yml) と同じ swift build → swift test --skip SMBeeE2ETests
# (検査の道具の自己テストだけは外す。下の test-self)
test:
	@+$(serial_run) $(MAKE) --no-print-directory test-all

# 本体。test の中で $(MAKE) test を呼ばない (包まないときに自分を呼び続ける)
test-all: build
	swift test --skip SMBeeE2ETests --skip SMBDebugOnlyDeclarationScannerSelfTests

# 検査の道具 (Tests の中の scanner) の自己テスト。make test は道具の出す結果 (SMBDebugOnlyDeclarationTests) だけを見る。
# CI の Test workflow は両方を回す
test-self:
	@+$(serial_run) $(MAKE) --no-print-directory test-self-all

test-self-all: build
	swift test --filter SMBDebugOnlyDeclarationScannerSelfTests

setup-hooks:
	git config core.hooksPath bin/hooks

# CI の job build-test (.github/workflows/test.yml) の step が呼ぶ strict lint。warning も落とす。
# swift build の build tool plugin は --strict を渡さないので、warning では止まらない。
# Xcode の無い Mac では sourcekitd を読めずに落ちるので TOOLCHAIN_DIR=/Library/Developer/CommandLineTools を付ける。
# check-e2e-class-runners は build の要らない数秒の検査で、CI では test-registration-coverage の job でも回る。
# テストを足す・動かす push の前に毎回走るよう、ここにも置く。lint は 238 で CI の strict lint と同じコマンドとして作り、
# 258 でこの検査まで広げた (CI でしか走らず、落ちる形のテストを push した)。TEST_ROOT / RUNNER_PATHS は fixture のテスト用の
# 差し替え口なので、親のシェルや make の引数から届かないよう外す。check-swift-version-pins (issue 232) も同じく数秒で、
# workflow に直に書いた Swift のバージョンが .swift-version と食い違うと落ちる。SWIFT_VERSION_PINS_ROOT も fixture 用の口。
# check-pipefail-early-exit (issue 0317) は git が追跡するシェルスクリプトと workflow の run を読み、パイプの後段の
# `grep -q` / `head` を落とす。追跡していない新しいスクリプトは読まないので、git add してから回す。
lint:
	swift package plugin --allow-writing-to-package-directory swiftlint -- lint --strict --no-cache
	env -u TEST_ROOT -u RUNNER_PATHS bin/ci/check-e2e-class-runners
	env -u SWIFT_VERSION_PINS_ROOT bin/ci/check-swift-version-pins
	bin/ci/check-pipefail-early-exit

# .swiftlint.yml の custom rule の自己テスト (fixture に当てる。issue 239)。push の前の make lint には入れず、
# CI の job build-test の step が毎回回す。custom rule を足す・regex や included / excluded を変えたら回す。
test-lint-rules:
	bin/ci/test-swiftlint-custom-rules

# unused_declaration / unused_import (analyzer rules)。build tool plugin の lint では走らない。
lint-analyze:
	bin/ci/lint-analyze

smoke:
	bin/e2e/smoke-agent

smoke-verbose:
	bin/e2e/smoke-all

verify-push:
	bin/ci/verify-agent-push
