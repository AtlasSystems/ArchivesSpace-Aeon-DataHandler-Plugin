require_relative "../spec_helper"

# The staff interface can run under a path (for example /staff/). The page
# script writes its addresses from the staff interface's root, so each one
# must pass through appUrl, which adds that path. There is no browser here,
# so these specs read the script's SOURCE text: a request or a navigation
# that skips appUrl fails here instead of failing only on sites that run
# the staff interface under a path.
RSpec.describe "aeon_mapping.js staff path handling" do
  let(:script_path) do
    File.expand_path("../../frontend/assets/javascripts/aeon_mapping.js", __dir__)
  end
  let(:source) { File.read(script_path) }

  it "sends every fetch through appUrl" do
    fetch_calls = source.scan(/return fetch\(([^,)]*)/).flatten
    expect(fetch_calls).not_to be_empty
    expect(fetch_calls).to all(start_with("appUrl("))
  end

  it "calls fetch only inside the two request helpers" do
    expect(source.scan(/[^.\w]fetch\([^)]/).length).to eq(2)
  end

  it "sends every page navigation through appUrl" do
    targets = source.scan(/window\.location\.href\s*=\s*(\S+)/).flatten
    expect(targets).not_to be_empty
    expect(targets).to all(start_with("appUrl("))
  end

  it "uses ArchivesSpace's own prefix helper" do
    expect(source).to include("AS.app_prefix(path)")
  end
end
