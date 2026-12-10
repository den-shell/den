# Homebrew Formula for Den Shell
# Usage:
#   brew install stacksjs/tap/den
#   brew install den.rb  (from local file)

class Den < Formula
  desc "Modern, fast, and feature-rich POSIX shell written in Zig"
  homepage "https://github.com/den-shell/den"
  version "0.2.4"
  license "MIT"

  on_macos do
    if Hardware::CPU.arm?
      url "https://github.com/den-shell/den/releases/download/v0.2.4/den-darwin-arm64-0.2.4.tar.gz"
      sha256 "2f2000ad4bd49177368f5092db0a33eb42e1a8943e06e3ae5c113d10684be66d"
    else
      url "https://github.com/den-shell/den/releases/download/v0.2.4/den-darwin-x64-0.2.4.tar.gz"
      sha256 "c772ebac6d99b7f881891d51a3619056faefac8cae06f8fb2263752f6b6a7257"
    end
  end

  on_linux do
    if Hardware::CPU.arm?
      url "https://github.com/den-shell/den/releases/download/v0.2.4/den-linux-arm64-0.2.4.tar.gz"
      sha256 "848091be7688e593879d1bdd7fb0ac52b4152ab9d9eab45aaa9185e78496d582"
    else
      url "https://github.com/den-shell/den/releases/download/v0.2.4/den-linux-x64-0.2.4.tar.gz"
      sha256 "b5f46d826959c8d4639553e54e4826b6b8faaa63b9a2392edaa53903d9e113dd"
    end
  end

  def install
    bin.install "den"

    # Install shell wrapper
    (bin/"den-wrapper").write <<~EOS
      #!/bin/sh
      export DEN_NONINTERACTIVE=1
      exec "#{bin}/den" "$@"
    EOS
    chmod 0755, bin/"den-wrapper"
  end

  def caveats
    <<~EOS
      Den Shell has been installed!

      To use Den as your default shell:
        1. Add to /etc/shells:
           echo "#{bin}/den" | sudo tee -a /etc/shells

        2. Change your default shell:
           chsh -s #{bin}/den

      To start using Den interactively:
        den

      For more information:
        den --help
    EOS
  end

  test do
    assert_match "Den Shell v#{version}", shell_output("#{bin}/den version")
    assert_match "Den Shell", shell_output("#{bin}/den --help")

    # Test basic command execution
    assert_equal "hello\n", shell_output("#{bin}/den exec 'echo hello'")
  end
end
