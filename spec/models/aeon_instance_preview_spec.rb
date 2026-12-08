require_relative "../spec_helper"

# The staff UI's Live Preview for the Instance / Container rules. Those rules
# run once per instance of a record, so the preview is one trace per
# instance. The endpoints that serve it only run inside a live ArchivesSpace;
# these specs cover the model-layer logic they delegate to.
RSpec.describe "Instance / Container rule preview" do
  let(:container_instance) do
    {
      "instance_type" => "Mixed Materials",
      "sub_container" => {
        "type_2"        => "Folder",
        "indicator_2"   => "3",
        "top_container" => {
          "_resolved" => {
            "uri"                 => "/repositories/2/top_containers/1",
            "type"                => "Box",
            "indicator"           => "1",
            "barcode"             => "BC0001",
            "container_locations" => []
          }
        }
      }
    }
  end

  let(:digital_object_instance) do
    {
      "instance_type"  => "digital_object",
      "digital_object" => {
        "ref"       => "/repositories/2/digital_objects/1",
        "_resolved" => {
          "uri"               => "/repositories/2/digital_objects/1",
          "title"             => "Letter scan",
          "digital_object_id" => "DO-001"
        }
      }
    }
  end

  let(:record_json) do
    { "uri" => "/repositories/2/archival_objects/5",
      "instances" => [container_instance, digital_object_instance] }
  end

  let(:saved_rules) { AeonMappingEngine.rules_for(TEST_INSTANCE_CONSUMER_ID, nil, "instance") }

  before { seed_default_rules_from_yaml! }

  describe "AeonMapperBase.instance_previews" do
    it "returns one trace per instance, digital-object instances included" do
      traces = AeonMapperBase.instance_previews(record_json, saved_rules)
      expect(traces.map { |t| t["instance_kind"] }).to eq(%w[container digital_object])
    end

    it "maps each instance with the given rules" do
      container, digital_object = AeonMapperBase.instance_previews(record_json, saved_rules)
      expect(container["mapped_output"]).to include("ItemVolume" => "Box 1", "ItemIssue" => "Folder 3",
                                                    "ItemNumber" => "BC0001")
      expect(digital_object["mapped_output"]).to include("ItemVolume" => "Letter scan",
                                                         "ItemNumber" => "DO-001")
    end

    it "matches what the data endpoints send for the same record" do
      previewed = AeonMapperBase.instance_previews(record_json, saved_rules).map { |t| t["mapped_output"] }
      sent = AeonMapperBase.extract_instances(record_json, nil, include_digital_objects: true,
                                                                consumer_id: TEST_INSTANCE_CONSUMER_ID)
      expect(previewed).to eq(sent)
    end

    it "reports what the predefined extractors read from each instance" do
      container, = AeonMapperBase.instance_previews(record_json, saved_rules)
      expect(container["extracted_values"]).to include("top_container_label" => "Box 1",
                                                       "top_container_barcode" => "BC0001")
    end

    it "labels each instance by its container, or by its digital object's title" do
      traces = AeonMapperBase.instance_previews(record_json, saved_rules)
      expect(traces.map { |t| t["label"] }).to eq(["Box 1, Folder 3", "Letter scan"])
    end

    it "evaluates the rules it is given" do
      other_rules = [{ aeon_field_name: "ItemVolume", transformation_type: "simple", options: {}, enabled: true,
                   sort_order: 0,
                   sources: [{ source_type: "predefined", source_value: "top_container_barcode" }] }]
      container, = AeonMapperBase.instance_previews(record_json, other_rules)
      expect(container["mapped_output"]).to eq("ItemVolume" => "BC0001")
    end

    it "keeps a trace for an instance whose rules all come out empty" do
      bare = { "instances" => [{ "instance_type" => "Mixed Materials" }] }
      traces = AeonMapperBase.instance_previews(bare, saved_rules)
      expect(traces.length).to eq(1)
      expect(traces.first["mapped_output"]).not_to have_key("ItemVolume")
      expect(traces.first["label"]).to be_nil
    end

    it "returns no traces for a record without instances" do
      expect(AeonMapperBase.instance_previews({ "instances" => [] }, saved_rules)).to eq([])
      expect(AeonMapperBase.instance_previews({}, saved_rules)).to eq([])
    end
  end

  describe "AeonMapperBase.preview_traces" do
    let(:title_rule) do
      [{ aeon_field_name: "ItemTitle", transformation_type: "simple", options: {}, enabled: true,
         sort_order: 0, sources: [{ source_type: "predefined", source_value: "title" }] }]
    end

    it "returns one trace for a record, without an instance heading" do
      traces = AeonMapperBase.preview_traces("archival_object", record_json.merge("title" => "Letters"), title_rule)
      expect(traces.length).to eq(1)
      expect(traces.first.keys).to match_array(%w[extracted_values mapped_output])
      expect(traces.first["extracted_values"]).to include("title" => "Letters")
      expect(traces.first["mapped_output"]).to include("ItemTitle" => "Letters")
    end

    it "returns one trace per instance for the Instance / Container rules" do
      expect(AeonMapperBase.preview_traces("instance", record_json, saved_rules))
        .to eq(AeonMapperBase.instance_previews(record_json, saved_rules))
    end
  end

  describe "AeonMapperBase.preview_load_type" do
    it "loads the tab's own record type" do
      %w[archival_object resource accession digital_object].each do |type|
        expect(AeonMapperBase.preview_load_type(type, type)).to eq(type)
      end
    end

    it "loads an archival object, a resource, or an accession for the Instance / Container tab" do
      %w[archival_object resource accession].each do |type|
        expect(AeonMapperBase.preview_load_type("instance", type)).to eq(type)
      end
    end

    it "refuses a record of another type" do
      expect(AeonMapperBase.preview_load_type("archival_object", "resource")).to be_nil
      expect(AeonMapperBase.preview_load_type("resource", "archival_object")).to be_nil
      expect(AeonMapperBase.preview_load_type("instance", "digital_object")).to be_nil
    end

    it "refuses a URI that names no mappable record type" do
      expect(AeonMapperBase.preview_load_type("archival_object", nil)).to be_nil
      expect(AeonMapperBase.preview_load_type("instance", nil)).to be_nil
    end
  end

  describe "AeonMapperBase.preview_load_type_error" do
    it "names the kind of record URI each tab needs" do
      expect(AeonMapperBase.preview_load_type_error("archival_object"))
        .to eq("To preview these rules, enter the URI of an archival object.")
      expect(AeonMapperBase.preview_load_type_error("accession"))
        .to eq("To preview these rules, enter the URI of an accession.")
      expect(AeonMapperBase.preview_load_type_error("resource"))
        .to eq("To preview these rules, enter the URI of a resource.")
      expect(AeonMapperBase.preview_load_type_error("digital_object"))
        .to eq("To preview these rules, enter the URI of a digital object.")
      expect(AeonMapperBase.preview_load_type_error("instance"))
        .to eq("To preview Instance / Container rules, enter the URI of an archival object, " \
               "a resource, or an accession.")
    end
  end

  describe "AeonMapperBase.parse_record_uri" do
    it "reads the repository, the record type, and the id" do
      expect(AeonMapperBase.parse_record_uri("/repositories/12/archival_objects/5"))
        .to eq(repo_id: 12, record_type: "archival_object", id: 5)
    end

    it "reads each mappable record type" do
      {
        "/repositories/2/resources/7"       => "resource",
        "/repositories/2/accessions/3"      => "accession",
        "/repositories/2/digital_objects/9" => "digital_object"
      }.each do |uri, record_type|
        expect(AeonMapperBase.parse_record_uri(uri)[:record_type]).to eq(record_type)
      end
    end

    it "keeps the repository and id of a URI that names no mappable record type" do
      expect(AeonMapperBase.parse_record_uri("/repositories/2/top_containers/1"))
        .to eq(repo_id: 2, record_type: nil, id: 1)
      expect(AeonMapperBase.parse_record_uri("/repositories/2/instances/1"))
        .to eq(repo_id: 2, record_type: nil, id: 1)
    end

    it "returns nil for text that is not a record URI" do
      ["", nil, "/repositories/2/archival_objects/5/edit", "/agents/people/1"].each do |uri|
        expect(AeonMapperBase.parse_record_uri(uri)).to be_nil, "expected nil for #{uri.inspect}"
      end
    end
  end

  describe "AeonPredefinedExtractors.extract_all" do
    it "returns every value the record type's extractors read, and leaves out the empty ones" do
      enriched = AeonMapperBase.enriched_instances(record_json, include_digital_objects: true).first.last
      values = AeonPredefinedExtractors.extract_all("instance", enriched)
      expect(values).to include("top_container_label" => "Box 1", "top_container_barcode" => "BC0001")
      expect(values).not_to have_key("digital_object_title")
    end
  end
end
