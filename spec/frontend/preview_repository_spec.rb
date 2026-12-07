require_relative "../spec_helper"

# The Live Preview of one repository takes records from that repository only.
# ArchivesSpace's own staff search covers the repository selected in the
# staff interface's repository menu, which can differ from the repository
# chosen on the Aeon Mapping page. So the Browse dialog searches through the
# plugin's own proxy, and the page remembers one record per repository.
# There is no browser or Rails here, so these specs read the SOURCE text.
RSpec.describe "Live Preview repository handling" do
  def plugin_file(path)
    File.read(File.expand_path("../../#{path}", __dir__))
  end

  let(:script)     { plugin_file("frontend/assets/javascripts/aeon_mapping.js") }
  let(:routes)     { plugin_file("frontend/routes.rb") }
  let(:controller) { plugin_file("frontend/controllers/aeon_mapping_controller.rb") }

  it "searches through the plugin's proxy, not the staff interface's search" do
    expect(script).to include("'/plugins/aeon_mapping/preview/search'")
    expect(script).not_to match(%r{'/search[?']})
  end

  it "sends the chosen repository with the search" do
    search_function = script[/function runRecordBrowserSearch\(.*?\n  \}/m]
    expect(search_function).to include("&repo_id=")
  end

  it "routes the search as a GET with two segments after aeon_mapping" do
    # A one-segment GET under /plugins/aeon_mapping/ hits ArchivesSpace's
    # automatic /:id route (see the header of frontend/routes.rb).
    expect(routes).to include('match "/plugins/aeon_mapping/preview/search" => ' \
                              '"aeon_mapping#preview_search", :via => [:get]')
  end

  it "searches all three record types the Instance / Container preview accepts" do
    expect(controller).to include('"instance"        => %w[archival_object resource accession]')
    expect(script).not_to include("recordType = 'archival_object'")
  end

  it "matches the backend's list of record types for the Instance / Container preview" do
    frontend_types = controller[/"instance"\s*=> %w\[([^\]]*)\]/, 1].split
    expect(frontend_types).to eq(AeonMapperBase::INSTANCE_PREVIEW_RECORD_TYPES)
  end

  it "limits the search action to system administrators, like every other action" do
    access_list = controller[/set_access_control "administer_system" => %i\[(.*?)\]/m, 1]
    expect(access_list.split).to include("preview_search")
  end

  it "remembers the last record per repository, not only per tab" do
    key_function = script[/function recordUriStorageKey\(recordType\) \{.*?\n  \}/m]
    expect(key_function).to include("pageState.repoId")
  end
end
