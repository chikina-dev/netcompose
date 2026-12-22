class Netcompose < Formula
  desc "Run Compose services with static IPv4 addresses on Apple silicon"
  homepage "https://github.com/chikina-dev/netcompose"
  url "https://github.com/chikina-dev/netcompose/releases/download/v0.1.0/netcompose-macos-arm64.tar.gz"
  sha256 "ae47bd3fc115b7afce6ff3b7b1f5c709f4dbf05756179b9a32a48203767ba5da"

  head do
    url "https://github.com/chikina-dev/netcompose.git", branch: "main"
    depends_on xcode: ["26.2", :build]
  end

  depends_on arch: :arm64
  depends_on macos: :tahoe

  def install
    if build.head?
      system "make", "build", "CONFIGURATION=release", "SWIFT_FLAGS=--disable-sandbox -j #{ENV.make_jobs}"
      bin.install ".build/netcompose/release/netcompose", ".build/netcompose/release/netcomposed"
    else
      bin.install "netcompose", "netcomposed"
    end
  end

  def caveats
    <<~EOS
      Start Apple Container with `container system start` before starting netcompose.
    EOS
  end

  service do
    run [opt_bin/"netcomposed"]
    keep_alive true
    error_log_path var/"log/netcomposed.log"
    stop_timeout 30
  end

  test do
    (testpath/"compose.yml").write <<~YAML
      name: smoke
      services:
        web:
          image: alpine:3.22
          networks:
            lan:
              ipv4_address: 172.29.231.2
      networks:
        lan:
          ipam:
            config:
              - subnet: 172.29.231.0/24
    YAML
    assert_match "172.29.231.2", shell_output("#{bin}/netcompose config")
    system "/usr/bin/codesign", "--verify", "--strict", bin/"netcompose", bin/"netcomposed"
    assert_match "com.apple.security.virtualization",
                 shell_output("/usr/bin/codesign -d --entitlements - #{bin}/netcomposed 2>/dev/null")
  end
end
