require "./spec_helper"
require "./support/scripted_server"

private class UsagePrinter < DeepL::CLI
  def render_products(usage : DeepL::UsagePro) : String
    String.build do |output|
      print_usage_products(usage, output)
    end
  end
end

private class WriteLanguageNormalizer < DeepL::CLI
  def normalize(language : String?) : String?
    normalize_write_language(language)
  end
end

private class TranslationOptionValidator < DeepL::CLI
  def validate : Nil
    validate_translation_options
  end
end

private class DocumentFileOperations < DeepL::CLI
  def save_handle_file(handle : DeepL::DocumentHandle, path : Path) : Nil
    save_document_handle_file(handle, path)
  end

  def link_output_file(temporary_path : Path, output_path : Path) : Path
    link_document_output_file(temporary_path, output_path)
  end
end

describe DeepL do
  it "has a version number" do
    DeepL::CLI::VERSION.should be_a(String)
  end

  it "prints non-empty Pro products without deprecated character fields" do
    usage = DeepL::UsagePro.from_json(<<-JSON)
      {
        "character_count": 0,
        "character_limit": 1,
        "products": [
          {
            "product_type": "translate",
            "billing_unit": "characters",
            "api_key_unit_count": 42,
            "account_unit_count": 84,
            "character_count": 100,
            "api_key_character_count": 50
          },
          {
            "billing_unit": "minutes"
          }
        ]
      }
      JSON

    expected = <<-TEXT
      products:
        product 1:
          product_type: translate
          billing_unit: characters
          api_key_unit_count: 42
          account_unit_count: 84
        product 2:
          billing_unit: minutes
      TEXT
    UsagePrinter.new.render_products(usage).should eq(expected + "\n")
  end

  it "does not print empty Pro products" do
    usage = DeepL::UsagePro.from_json(%({"character_count":0,"character_limit":1}))

    UsagePrinter.new.render_products(usage).should eq("")
  end

  it "prints legacy per-product character counts when unit counts are missing" do
    usage = DeepL::UsagePro.from_json(<<-JSON)
      {
        "products": [
          {"product_type":"translate","character_count":120,"api_key_character_count":0},
          {"product_type":"write","billing_unit":"characters","account_unit_count":8,"api_key_character_count":3},
          {"product_type":"speechToText","billing_unit":"minutes","character_count":200}
        ]
      }
      JSON

    output = UsagePrinter.new.render_products(usage)
    output.should contain("product_type: translate\n    billing_unit: characters\n    api_key_unit_count: 0\n    account_unit_count: 120\n")
    output.should contain("product_type: write\n    billing_unit: characters\n    api_key_unit_count: 3\n    account_unit_count: 8\n")
    output.should end_with("product_type: speechToText\n    billing_unit: minutes\n")
  end

  it "forwards current text translation options with default XML outline detection" do
    server = ScriptedServer.new([
      ScriptedServer::Response.new(
        200,
        %({"translations":[{"detected_source_language":"EN","text":"Hallo"}]}),
        {"Content-Type" => "application/json"},
      ),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        [
          "run", "src/cli.cr", "--", "text",
          "--input", "hello", "--from", "EN", "--to", "DE",
          "--glossary-id", "glossary-1",
          "--glossary-id", "glossary-2",
          "--tag-handling", "xml",
        ],
        env: cli_test_env(server),
        output: stdout,
        error: stderr
      )
    ensure
      server.close
    end

    status.success?.should be_true
    stdout.to_s.should eq("Hallo\n")
    stderr.to_s.should_not contain("ERROR")
    server.requests.map { |request| {request.method, request.resource} }.should eq([
      {"POST", "/v2/translate"},
    ])

    body = JSON.parse(server.requests.first.body)
    body["glossary_ids"].as_a.map(&.as_s).should eq(["glossary-1", "glossary-2"])
    body["tag_handling"].as_s.should eq("xml")
    body["outline_detection"]?.should be_nil
  end

  it "forwards manual and explicit XML outline detection settings" do
    cases = [
      {["--splitting-tags", "par,title"], false},
      {["--outline-detection"], true},
      {["--no-outline-detection"], false},
    ]
    server = ScriptedServer.new(Array.new(cases.size) do
      ScriptedServer::Response.new(
        200,
        %({"translations":[{"detected_source_language":"EN","text":"Hallo"}]}),
        {"Content-Type" => "application/json"},
      )
    end)

    begin
      cases.each do |flags, expected|
        stderr = IO::Memory.new
        status = Process.run(
          "crystal",
          ["run", "src/cli.cr", "--", "text", "--input", "<par>Hello</par>", "--to", "DE", "--tag-handling", "xml"] + flags,
          env: cli_test_env(server),
          output: IO::Memory.new,
          error: stderr,
        )

        status.success?.should be_true
        stderr.to_s.should_not contain("ERROR")
        request = server.requests.last
        {request.method, request.resource}.should eq({"POST", "/v2/translate"})
        body = JSON.parse(request.body)
        body["outline_detection"].as_bool.should eq(expected)
        if flags.first == "--splitting-tags"
          body["splitting_tags"].as_a.map(&.as_s).should eq(["par", "title"])
        end
      end
    ensure
      server.close
    end
  end

  it "validates advanced translation options before sending a request" do
    validator = TranslationOptionValidator.new
    validator.option.glossary_ids = ["glossary-1"]
    validator.option.glossary_name = "MyGlossary"
    expect_raises(ArgumentError, "--glossary-id cannot be combined with --glossary.") do
      validator.validate
    end
  end

  it "lets DeepL detect the text source language for a multilingual glossary by name" do
    glossaries = %({"glossaries":[{"glossary_id":"glossary-1","name":"MyGlossary","dictionaries":[{"source_lang":"en","target_lang":"ja"},{"source_lang":"de","target_lang":"ja"}],"creation_time":"2026-09-23T00:00:00Z"}]})
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, glossaries, {"Content-Type" => "application/json"}),
      ScriptedServer::Response.new(
        200,
        %({"translations":[{"detected_source_language":"EN","text":"こんにちは"}]}),
        {"Content-Type" => "application/json"},
      ),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "text", "--input", "hello", "--to", "JA", "-g", "MyGlossary", "-D"],
        env: cli_test_env(server),
        output: stdout,
        error: stderr
      )
    ensure
      server.close
    end

    status.success?.should be_true
    stdout.to_s.should eq("こんにちは\n")
    stderr.to_s.should contain("Detected source language: EN")
    server.requests.map { |request| {request.method, request.resource.split('?').first} }.should eq([
      {"GET", "/v3/glossaries"},
      {"POST", "/v2/translate"},
    ])
    body = JSON.parse(server.requests.last.body)
    body["source_lang"]?.should be_nil
    body["glossary_id"].as_s.should eq("glossary-1")
  end

  it "infers the document source language from the requested glossary target variant" do
    glossary = %({"glossary_id":"glossary-1","name":"MyGlossary","dictionaries":[{"source_lang":"en","target_lang":"pt-BR"},{"source_lang":"es","target_lang":"pt-PT"}],"creation_time":"2026-09-23T00:00:00Z"})
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, glossary, {"Content-Type" => "application/json"}),
      ScriptedServer::Response.new(200, %({"document_id":"document-id","document_key":"document-key"}), {"Content-Type" => "application/json"}),
    ])
    stderr = IO::Memory.new
    handle_path = File.tempname("deepl-cli-glossary", ".json")

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "doc", "--upload-only", "--handle", handle_path, "--to", "PT-BR", "--glossary-id", "glossary-1", "spec/fixtures/proton_beams.txt"],
        env: cli_test_env(server),
        error: stderr,
      )
    ensure
      server.close
      File.delete?(handle_path)
    end

    status.success?.should be_true
    server.requests.map(&.resource).should eq(["/v3/glossaries/glossary-1", "/v2/document"])
    body = server.requests.last.body
    body.should contain("name=\"source_lang\"\r\n\r\nEN\r\n")
    body.should contain("name=\"target_lang\"\r\n\r\nPT-BR\r\n")
  end

  it "requires --from when the document glossary source language is ambiguous" do
    glossary = %({"glossary_id":"glossary-1","name":"MyGlossary","dictionaries":[{"source_lang":"en","target_lang":"ja"},{"source_lang":"de","target_lang":"ja"}],"creation_time":"2026-09-23T00:00:00Z"})
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, glossary, {"Content-Type" => "application/json"}),
    ])
    stderr = IO::Memory.new
    handle_path = File.tempname("deepl-cli-glossary", ".json")

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "doc", "--upload-only", "--handle", handle_path, "--to", "JA", "--glossary-id", "glossary-1", "spec/fixtures/proton_beams.txt"],
        env: cli_test_env(server),
        error: stderr
      )
    ensure
      server.close
      File.delete?(handle_path)
    end

    status.success?.should be_false
    stderr.to_s.should contain("multiple source languages for JA (EN, DE). Specify --from.")
    server.requests.map { |request| {request.method, request.resource} }.should eq([
      {"GET", "/v3/glossaries/glossary-1"},
    ])
  end

  it "sends text glossary IDs without looking up their languages" do
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, %({"translations":[{"detected_source_language":"EN","text":"Olá"}]}), {"Content-Type" => "application/json"}),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "text", "--input", "hello", "--to", "PT-BR", "--glossary-id", "glossary-1,glossary-2"],
        env: cli_test_env(server),
        output: stdout,
        error: stderr,
      )
    ensure
      server.close
    end

    status.success?.should be_true
    stdout.to_s.should eq("Olá\n")
    server.requests.map(&.resource).should eq(["/v2/translate"])
    body = JSON.parse(server.requests.first.body)
    body["source_lang"]?.should be_nil
    body["glossary_ids"].as_a.map(&.as_s).should eq(["glossary-1", "glossary-2"])
  end

  it "rejects blank input before sending text to DeepL" do
    server = ScriptedServer.new([] of ScriptedServer::Response)
    cases = [
      {["text"], " \t\n"},
      {["rephrase", "--input", ""], "other text from stdin"},
      {["correct", "--input", "\e[0m"], ""},
    ]

    begin
      cases.each do |args, input|
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        status = Process.run(
          "crystal",
          ["run", "src/cli.cr", "--"] + args,
          env: cli_test_env(server),
          input: IO::Memory.new(input),
          output: stdout,
          error: stderr,
        )

        status.success?.should be_false
        stdout.to_s.should be_empty
        stderr.to_s.should contain("No input text was provided.")
      end
      server.requests.should be_empty
    ensure
      server.close
    end
  end

  it "normalizes CLI language codes for the Write API" do
    normalizer = WriteLanguageNormalizer.new

    normalizer.normalize("EN").should eq("en")
    normalizer.normalize("EN-GB").should eq("en-GB")
    normalizer.normalize("PT-BR").should eq("pt-BR")
    normalizer.normalize("ZH-HANS").should eq("zh-Hans")
    normalizer.normalize(nil).should be_nil
  end

  it "normalizes glossary language codes for the multilingual glossary API" do
    server = ScriptedServer.new([
      ScriptedServer::Response.new(
        201,
        %({"glossary_id":"glossary-1","name":"Test Glossary","dictionaries":[{"source_lang":"en","target_lang":"de"}],"creation_time":"2026-09-23T00:00:00Z"}),
        {"Content-Type" => "application/json"},
      ),
    ])
    input = File.tempfile("deepl-cli-glossary", ".tsv")
    input.puts "source\ttarget"
    input.close
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "glossary", "create", "-n", "Test Glossary", "-f", "EN", "-t", "DE", input.path],
        env: cli_test_env(server),
        output: stdout,
        error: stderr,
      )
    ensure
      server.close
      File.delete?(input.path)
    end

    status.success?.should be_true
    server.requests.map { |request| {request.method, request.resource} }.should eq([{"POST", "/v3/glossaries"}])
    dictionary = JSON.parse(server.requests.first.body)["dictionaries"].as_a.first
    dictionary["source_lang"].as_s.should eq("en")
    dictionary["target_lang"].as_s.should eq("de")
  end

  it "separates glossary entries in output files by name and ID" do
    entries = ["one\teins", "", "two\tzwei\n", "three\tdrei", "\nfour\tvier"]
    glossaries = entries.map_with_index do |_, index|
      {
        glossary_id:   "glossary-#{index}",
        name:          "Glossary #{index}",
        dictionaries:  [{source_lang: "en", target_lang: "de"}],
        creation_time: "2026-09-23T00:00:00Z",
      }
    end

    {false, true}.each do |by_id|
      responses = [] of ScriptedServer::Response
      glossaries.each_with_index do |glossary, index|
        metadata = by_id ? glossary.to_json : {glossaries: glossaries}.to_json
        dictionaries = {dictionaries: [{source_lang: "en", target_lang: "de", entries: entries[index]}]}.to_json
        responses << ScriptedServer::Response.new(200, metadata, {"Content-Type" => "application/json"})
        responses << ScriptedServer::Response.new(200, dictionaries, {"Content-Type" => "application/json"})
      end

      server = ScriptedServer.new(responses)
      output_dir = File.tempname("deepl-cli-glossary", nil)
      Dir.mkdir(output_dir, 0o700)
      output = File.join(output_dir, "entries.tsv")
      File.write(output, "existing contents")
      original_permissions = File.info(output).permissions
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      args = ["run", "src/cli.cr", "--", "glossary", "view"]
      args << "--id" if by_id
      args.concat(["--from", "EN", "--to", "DE", "--output", output])
      args.concat(glossaries.map { |glossary| by_id ? glossary[:glossary_id] : glossary[:name] })

      begin
        status = Process.run("crystal", args, env: cli_test_env(server), output: stdout, error: stderr)

        status.success?.should be_true
        stdout.to_s.should eq("")
        File.read(output).should eq("one\teins\ntwo\tzwei\nthree\tdrei\nfour\tvier")
        File.info(output).permissions.should eq(original_permissions)
        Dir.children(output_dir).should eq(["entries.tsv"])
      ensure
        server.close
        File.delete?(output)
        Dir.delete(output_dir)
      end
    end
  end

  it "preserves glossary output when a request fails" do
    glossary = {
      glossary_id:   "glossary-1",
      name:          "First",
      dictionaries:  [{source_lang: "en", target_lang: "de"}],
      creation_time: "2026-09-23T00:00:00Z",
    }
    headers = {"Content-Type" => "application/json"}

    {false, true}.each do |by_id|
      {false, true}.each do |after_first|
        responses = [] of ScriptedServer::Response
        if after_first
          metadata = by_id ? glossary.to_json : {glossaries: [glossary]}.to_json
          responses << ScriptedServer::Response.new(200, metadata, headers)
          responses << ScriptedServer::Response.new(
            200,
            %({"dictionaries":[{"source_lang":"en","target_lang":"de","entries":"one\\teins"}]}),
            headers,
          )
        end
        responses << ScriptedServer::Response.new(404)

        server = ScriptedServer.new(responses)
        output_dir = File.tempname("deepl-cli-glossary", nil)
        Dir.mkdir(output_dir)
        output = File.join(output_dir, "entries.tsv")
        File.write(output, "existing contents")
        stderr = IO::Memory.new
        args = ["run", "src/cli.cr", "--", "glossary", "view"]
        args << "--id" if by_id
        args.concat(["--from", "EN", "--to", "DE", "--output", output])
        args.concat([by_id ? "glossary-1" : "First", "missing"])

        begin
          status = Process.run("crystal", args, env: cli_test_env(server), error: stderr)

          status.success?.should be_false
          stderr.to_s.should contain("ERROR")
          stderr.to_s.should_not contain("are written to")
          server.requests.size.should eq(after_first ? 3 : 1)
          File.read(output).should eq("existing contents")
          Dir.children(output_dir).should eq(["entries.tsv"])
        ensure
          server.close
          File.delete?(output)
          Dir.delete(output_dir)
        end
      end
    end
  end

  it "preserves glossary output when no glossary is selected" do
    {false, true}.each do |by_id|
      server = ScriptedServer.new([
        ScriptedServer::Response.new(200, %({"glossaries":[]}), {"Content-Type" => "application/json"}),
      ])
      output = File.tempfile("deepl-cli-glossary", ".tsv")
      output.print("existing contents")
      output.close
      args = ["run", "src/cli.cr", "--", "glossary", "view"]
      args << "--id" if by_id
      args.concat(["--output", output.path])

      begin
        status = Process.run("crystal", args, env: cli_test_env(server))

        status.success?.should be_true
        File.read(output.path).should eq("existing contents")
      ensure
        server.close
        File.delete?(output.path)
      end
    end
  end

  it "updates glossary entries only when the editor succeeds" do
    {7, 0}.each do |editor_exit|
      server = ScriptedServer.new([
        ScriptedServer::Response.new(
          200,
          %({"glossary_id":"glossary-1","name":"Test Glossary","dictionaries":[{"source_lang":"en","target_lang":"de"}],"creation_time":"2026-09-23T00:00:00Z"}),
          {"Content-Type" => "application/json"},
        ),
        ScriptedServer::Response.new(
          200,
          %({"dictionaries":[{"source_lang":"en","target_lang":"de","entries":"old\\talt"}]}),
          {"Content-Type" => "application/json"},
        ),
        ScriptedServer::Response.new(
          200,
          %({"source_lang":"en","target_lang":"de","entry_count":1}),
          {"Content-Type" => "application/json"},
        ),
      ])
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      editor = Process.quote([
        "crystal", "eval", %Q(File.write(ARGV[0], "new\\tneu"); exit(#{editor_exit})), "--",
      ])

      begin
        status = Process.run(
          "crystal",
          ["run", "src/cli.cr", "--", "glossary", "edit", "--id", "--editor", editor, "glossary-1"],
          env: cli_test_env(server),
          output: stdout,
          error: stderr,
        )

        requests = server.requests.map { |request| {request.method, request.resource.split('?').first} }
        expected_reads = [
          {"GET", "/v3/glossaries/glossary-1"},
          {"GET", "/v3/glossaries/glossary-1/entries"},
        ]
        if editor_exit == 0
          status.success?.should be_true
          requests.should eq(expected_reads + [{"PUT", "/v3/glossaries/glossary-1/dictionaries"}])
          JSON.parse(server.requests.last.body)["entries"].as_s.should eq("new\tneu")
          stderr.to_s.should contain("is updated")
        else
          status.exit_code.should eq(1)
          stderr.to_s.should contain("Text editor failed (status: 7).")
          stderr.to_s.should_not contain("is updated")
          requests.should eq(expected_reads)
        end
      ensure
        server.close
      end
    end
  end

  it "uses an explicit target language to narrow glossary view pairs" do
    glossary_info = %({"glossaries":[{"glossary_id":"glossary-1","name":"MyGlossary","dictionaries":[{"source_lang":"en","target_lang":"ja"},{"source_lang":"de","target_lang":"fr"}],"creation_time":"2026-09-23T00:00:00Z"}]})
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, glossary_info, {"Content-Type" => "application/json"}),
      ScriptedServer::Response.new(
        200,
        %({"dictionaries":[{"source_lang":"en","target_lang":"ja","entries":"hello\\tこんにちは"}]}),
        {"Content-Type" => "application/json"},
      ),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "glossary", "view", "MyGlossary", "--to", "JA"],
        env: cli_test_env(server),
        output: stdout,
        error: stderr,
      )

      status.success?.should be_true
      stdout.to_s.should eq("hello\tこんにちは\n")
      stderr.to_s.should eq("")
      server.requests.map { |request| {request.method, request.resource.split('?').first} }.should eq([
        {"GET", "/v3/glossaries"},
        {"GET", "/v3/glossaries/glossary-1/entries"},
      ])
      server.requests.last.resource.should contain("source_lang=en")
      server.requests.last.resource.should contain("target_lang=ja")
    ensure
      server.close
    end
  end

  it "does not narrow glossary view pairs using the default target language" do
    glossary_info = %({"glossaries":[{"glossary_id":"glossary-1","name":"MyGlossary","dictionaries":[{"source_lang":"en","target_lang":"ja"},{"source_lang":"de","target_lang":"fr"}],"creation_time":"2026-09-23T00:00:00Z"}]})
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, glossary_info, {"Content-Type" => "application/json"}),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "glossary", "view", "MyGlossary"],
        env: cli_test_env(server).merge({"DEEPL_TARGET_LANG" => "JA"}),
        output: stdout,
        error: stderr,
      )

      status.exit_code.should eq(1)
      stderr.to_s.should contain("Selection cancelled")
      server.requests.map(&.resource).should eq(["/v3/glossaries"])
    ensure
      server.close
    end
  end

  it "uses v3 language discovery for source and target lists" do
    languages = <<-JSON
      [
        {"lang":"en","name":"English","usable_as_source":true,"usable_as_target":false,"status":"stable","features":{}},
        {"lang":"de","name":"German","usable_as_source":true,"usable_as_target":true,"status":"stable","features":{"formality":{"status":"stable"}}}
      ]
      JSON
    server = ScriptedServer.new([
      ScriptedServer::Response.new(200, languages, {"Content-Type" => "application/json"}),
      ScriptedServer::Response.new(200, languages, {"Content-Type" => "application/json"}),
    ])

    begin
      source_output = IO::Memory.new
      source_status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "--from"],
        env: cli_test_env(server),
        output: source_output,
        error: IO::Memory.new,
      )
      target_output = IO::Memory.new
      target_status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "--to"],
        env: cli_test_env(server),
        output: target_output,
        error: IO::Memory.new,
      )
    ensure
      server.close
    end

    source_status.success?.should be_true
    target_status.success?.should be_true
    source_output.to_s.should contain("EN     English")
    source_output.to_s.should contain("DE     German")
    target_output.to_s.should_not contain("English")
    target_output.to_s.should contain("supports formality")
    server.requests.map(&.resource).should eq([
      "/v3/languages?resource=translate_text",
      "/v3/languages?resource=translate_text",
    ])
  end

  it "lists Write languages for rephrase and correct when --from has no value" do
    languages = <<-JSON
      [
        {"lang":"en","name":"English","usable_as_source":true,"usable_as_target":false,"status":"stable","features":{}},
        {"lang":"en-US","name":"English (American)","usable_as_source":false,"usable_as_target":true,"status":"stable","features":{}},
        {"lang":"de","name":"German","usable_as_source":true,"usable_as_target":true,"status":"stable","features":{}},
        {"lang":"ja","name":"Japanese","usable_as_source":false,"usable_as_target":false,"status":"stable","features":{}}
      ]
      JSON
    commands = [
      ["rephrase", "-f"],
      ["correct", "--from"],
      ["rephrase", "--from="],
      ["correct", "--input", "hello", "-f"],
    ]
    server = ScriptedServer.new(Array.new(commands.size) do
      ScriptedServer::Response.new(200, languages, {"Content-Type" => "application/json"})
    end)

    begin
      commands.each do |command|
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        status = Process.run(
          "crystal",
          ["run", "src/cli.cr", "--"] + command,
          env: cli_test_env(server).merge({"DEEPL_TARGET_LANG" => "DE"}),
          output: stdout,
          error: stderr,
        )

        status.success?.should be_true
        stderr.to_s.should eq("")
        server.requests.last.resource.should eq("/v3/languages?resource=write")
        stdout.to_s.should contain("EN-US  English (American)")
        stdout.to_s.should contain("- DE     German")
        stdout.to_s.should_not contain("EN     English")
        stdout.to_s.should_not contain("Japanese")
        stdout.to_s.should_not contain("+ DE")
      end

      server.requests.map { |request| {request.method, request.resource} }.should eq(
        Array.new(commands.size) { {"GET", "/v3/languages?resource=write"} }
      )
    ensure
      server.close
    end
  end

  it "lists document source and target languages when their options have no values" do
    languages = <<-JSON
      [
        {"lang":"en","name":"English","usable_as_source":true,"usable_as_target":false,"status":"stable","features":{}},
        {"lang":"ja","name":"Japanese","usable_as_source":true,"usable_as_target":true,"status":"stable","features":{}},
        {"lang":"de","name":"German","usable_as_source":true,"usable_as_target":true,"status":"stable","features":{"formality":{"status":"stable"}}},
        {"lang":"fr","name":"French","usable_as_source":false,"usable_as_target":true,"status":"stable","features":{}}
      ]
      JSON
    commands = [
      {["doc", "-f"], true},
      {["doc", "--from"], true},
      {["doc", "--from="], true},
      {["doc", "input.pdf", "-f"], true},
      {["doc", "-f", "--upload-only"], true},
      {["doc", "--upload-only", "-f"], true},
      {["doc", "-t"], false},
      {["doc", "--to"], false},
      {["doc", "--to="], false},
      {["doc", "input.pdf", "-t"], false},
      {["doc", "-t", "--upload-only"], false},
      {["doc", "--upload-only", "-t"], false},
    ]
    server = ScriptedServer.new(Array.new(commands.size) do
      ScriptedServer::Response.new(200, languages, {"Content-Type" => "application/json"})
    end)

    begin
      commands.each do |command, source|
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        status = Process.run(
          "crystal",
          ["run", "src/cli.cr", "--"] + command,
          env: cli_test_env(server).merge({"DEEPL_TARGET_LANG" => "JA"}),
          output: stdout,
          error: stderr,
        )

        status.success?.should be_true
        stderr.to_s.should eq("")
        server.requests.last.resource.should eq("/v3/languages?resource=translate_document")
        stdout.to_s.should contain("JA     Japanese")
        stdout.to_s.should contain("DE     German")
        stdout.to_s.should contain("supports formality")
        if source
          stdout.to_s.should contain("EN     English")
          stdout.to_s.should_not contain("French")
        else
          stdout.to_s.should contain("+ JA     Japanese")
          stdout.to_s.should contain("FR     French")
          stdout.to_s.should_not contain("English")
        end
      end

      server.requests.map { |request| {request.method, request.resource} }.should eq(
        Array.new(commands.size) { {"GET", "/v3/languages?resource=translate_document"} }
      )
    ensure
      server.close
    end
  end

  it "prints document command help to stderr when the input file is missing" do
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    status = Process.run(
      "crystal",
      ["run", "src/cli.cr", "--", "doc"],
      output: stdout,
      error: stderr
    )

    status.success?.should be_false
    stdout.to_s.should eq("")
    stderr_output = stderr.to_s
    stderr_output.should contain("[deepl-cli] ERROR: Input file is not specified")
    stderr_output.should contain("Usage: deepl doc [options] <file>")
  end

  it "reports invalid document intervals as option errors" do
    {"--interval" => "not-a-number", "-s" => "1e100"}.each do |flag, value|
      stdout = IO::Memory.new
      stderr = IO::Memory.new

      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "doc", flag, value],
        output: stdout,
        error: stderr,
      )

      status.exit_code.should eq(1)
      stdout.to_s.should eq("")
      stderr.to_s.should contain("[deepl-cli] ERROR: Invalid --interval value: #{value.inspect}.")
      stderr.to_s.should contain("Usage: deepl doc [options] <file>")
      stderr.to_s.should_not contain("Unhandled exception")
    end
  end

  it "rejects invalid document polling intervals before upload" do
    {"0", "NaN"}.each do |interval|
      server = ScriptedServer.new([
        ScriptedServer::Response.new(
          200,
          %({"document_id":"mock-document-id","document_key":"mock-document-key"}),
          {"Content-Type" => "application/json"},
        ),
      ])
      input = File.tempfile("deepl-cli-spec", ".txt")
      input.puts "hello"
      input.close
      handle_path = Path["#{input.path}.handle"]
      stdout = IO::Memory.new
      stderr = IO::Memory.new

      begin
        status = Process.run(
          "crystal",
          ["run", "src/cli.cr", "--", "doc", "--interval", interval, "--handle", handle_path.to_s, input.path],
          env: cli_test_env(server),
          output: stdout,
          error: stderr,
        )

        status.exit_code.should eq(1)
        stdout.to_s.should eq("")
        stderr.to_s.should contain("Document polling interval must be positive.")
        server.requests.should be_empty
        File.exists?(handle_path).should be_false
      ensure
        server.close
        File.delete?(input.path)
        File.delete?(handle_path)
      end
    end
  end

  it "rejects using the source document as the output before uploading" do
    dir = Path[File.tempname("deepl-cli-output-spec")]
    Dir.mkdir(dir, 0o700)
    input = dir / "original.txt"
    hard_link = dir / "linked.txt"
    symlink = dir / "symlink.txt"
    begin
      File.write(input, "original document")
      File.link(input, hard_link)
      outputs = [dir / "." / input.basename, hard_link]
      {% if flag?(:unix) %}
        File.symlink(input, symlink)
        outputs << symlink
      {% end %}

      server = ScriptedServer.new([] of ScriptedServer::Response)
      outputs.each do |output|
        stderr = IO::Memory.new
        status = Process.run(
          "crystal", ["run", "src/cli.cr", "--", "doc", "-o", output.to_s, input.to_s],
          env: cli_test_env(server), error: stderr,
        )

        status.exit_code.should eq(1)
        stderr.to_s.should contain("Output file and input document must be different.")
        server.requests.should be_empty
        File.read(input).should eq("original document")
        File.exists?("#{input}.deepl-handle.json").should be_false
      end
    ensure
      server.try &.close
      File.delete?(symlink)
      File.delete?(hard_link)
      File.delete?(input)
      Dir.delete(dir)
    end
  end

  it "rejects a directory as the document handle before upload" do
    {false, true}.each do |upload_only|
      server = ScriptedServer.new([
        ScriptedServer::Response.new(
          200,
          %({"document_id":"mock-document-id","document_key":"mock-document-key"}),
          {"Content-Type" => "application/json"},
        ),
      ])
      input = File.tempfile("deepl-cli-spec", ".txt")
      input.puts "hello"
      input.close
      handle_path = Path["#{input.path}.handle"]
      Dir.mkdir(handle_path)
      existing_file = handle_path / "existing.txt"
      File.write(existing_file, "keep")
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      args = ["run", "src/cli.cr", "--", "doc"]
      args << "--upload-only" if upload_only
      args.concat(["--handle", handle_path.to_s, input.path])

      begin
        status = Process.run("crystal", args, env: cli_test_env(server), output: stdout, error: stderr)

        status.exit_code.should eq(1)
        stdout.to_s.should eq("")
        stderr.to_s.should contain("Cannot write document handle before upload:")
        stderr.to_s.should contain("The document was not uploaded.")
        stderr.to_s.should contain("Document handle path is a directory.")
        server.requests.should be_empty
        File.read(existing_file).should eq("keep")
      ensure
        server.close
        File.delete?(input.path)
        File.delete?(existing_file)
        Dir.delete(handle_path)
      end
    end
  end

  it "preserves an existing document handle and refuses to upload" do
    {false, true}.each do |upload_only|
      {false, true}.each do |explicit_handle|
        server = ScriptedServer.new([] of ScriptedServer::Response)
        input = File.tempfile("deepl-cli-spec", ".txt")
        input.puts "hello"
        input.close
        handle_path = explicit_handle ? Path["#{input.path}.handle"] : Path["#{input.path}.deepl-handle.json"]
        File.write(handle_path, "original handle")
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        args = ["run", "src/cli.cr", "--", "doc"]
        args << "--upload-only" if upload_only
        args.concat(["--handle", handle_path.to_s]) if explicit_handle
        args << input.path

        begin
          status = Process.run("crystal", args, env: cli_test_env(server), output: stdout, error: stderr)

          status.exit_code.should eq(1)
          stdout.to_s.should eq("")
          stderr.to_s.should contain("Document handle file already exists.")
          stderr.to_s.should contain("The document was not uploaded.")
          server.requests.should be_empty
          File.read(handle_path).should eq("original handle")
        ensure
          server.close
          File.delete?(input.path)
          File.delete?(handle_path)
        end
      end
    end
  end

  it "preserves a completed document handle for recovery if the destination appears after upload" do
    dir = File.tempname("deepl-cli-handle-spec", nil)
    Dir.mkdir(dir, 0o700)
    handle_path = Path[dir] / "handle.json"
    begin
      File.write(handle_path, "existing file")
      operations = DocumentFileOperations.new

      error = expect_raises(Exception) do
        operations.save_handle_file(DeepL::DocumentHandle.new("document-id", "secret-key"), handle_path)
      end

      error.message.to_s.should contain("document was uploaded")
      error.message.to_s.should contain("use --handle")
      File.read(handle_path).should eq("existing file")

      recovery_paths = Dir.children(dir).select(&.starts_with?("deepl-handle"))
      recovery_paths.size.should eq(1)
      recovery_path = Path[dir] / recovery_paths.first
      recovered = JSON.parse(File.read(recovery_path))
      recovered["document_id"].as_s.should eq("document-id")
      recovered["document_key"].as_s.should eq("secret-key")
      {% if flag?(:windows) %}
        File.info(recovery_path).permissions.should eq(File::Permissions.new(0o666))
      {% else %}
        File.info(recovery_path).permissions.should eq(File::Permissions.new(0o600))
      {% end %}
    ensure
      Dir.children(dir).each { |path| File.delete?(Path[dir] / path) }
      Dir.delete(dir)
    end
  end

  it "writes a recovery handle outside an unavailable destination directory" do
    dir = File.tempname("deepl-cli-handle-spec", nil)
    Dir.mkdir(dir, 0o700)
    handle_path = Path[dir] / "missing" / "handle.json"
    recovery_path : Path? = nil
    begin
      error = expect_raises(Exception) do
        DocumentFileOperations.new.save_handle_file(
          DeepL::DocumentHandle.new("document-id", "secret-key"),
          handle_path
        )
      end

      error.message.to_s.should contain("document was uploaded")
      error.message.to_s.should contain("use --handle")
      recovery_path = Path[error.message.to_s.match!(/preserved at (.+); use --handle/)[1]]
      recovered = JSON.parse(File.read(recovery_path))
      recovered["document_id"].as_s.should eq("document-id")
      recovered["document_key"].as_s.should eq("secret-key")
      {% if flag?(:windows) %}
        File.info(recovery_path).permissions.should eq(File::Permissions.new(0o666))
      {% else %}
        File.info(recovery_path).permissions.should eq(File::Permissions.new(0o600))
      {% end %}
    ensure
      File.delete?(recovery_path) if recovery_path
      Dir.delete(dir)
    end
  end

  it "chooses another automatic document output path instead of overwriting" do
    dir = File.tempname("deepl-cli-output-spec", nil)
    Dir.mkdir(dir, 0o700)
    output_path = Path[dir] / "input_JA.txt"
    temporary_path = Path[dir] / "download.tmp"
    generated_paths = [] of Path
    begin
      File.write(output_path, "original output")
      File.write(temporary_path, "translated output")

      result = DocumentFileOperations.new.link_output_file(temporary_path, output_path)
      generated_paths << result

      result.should_not eq(output_path)
      File.read(output_path).should eq("original output")
      File.read(result).should eq("translated output")
      File.read(temporary_path).should eq("translated output")

      second_result = DocumentFileOperations.new.link_output_file(temporary_path, output_path)
      generated_paths << second_result
      second_result.should_not eq(result)
      File.read(output_path).should eq("original output")
      File.read(result).should eq("translated output")
    ensure
      File.delete?(output_path)
      File.delete?(temporary_path)
      generated_paths.each { |path| File.delete?(path) unless path == output_path }
      Dir.delete(dir)
    end
  end

  it "prints glossary command help to stderr when the subcommand is missing" do
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    status = Process.run(
      "crystal",
      ["run", "src/cli.cr", "--", "glossary"],
      output: stdout,
      error: stderr
    )

    status.success?.should be_false
    stdout.to_s.should eq("")
    stderr_output = stderr.to_s
    stderr_output.should contain("[deepl-cli] ERROR: Subcommand is not specified")
    stderr_output.should contain("Usage: deepl glossary [options] <subcommand>")
  end

  it "prints explicit glossary help to stdout" do
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    status = Process.run(
      "crystal",
      ["run", "src/cli.cr", "--", "glossary", "--help"],
      output: stdout,
      error: stderr
    )

    status.success?.should be_true
    stdout.to_s.should contain("Usage: deepl glossary [options] <subcommand>")
    {% if flag?(:darwin) %}
      # Crystal's macOS linker can emit a non-fatal warning.
      stderr.to_s.lines.reject { |line| line.starts_with?("ld: warning:") }.join.should eq("")
    {% else %}
      stderr.to_s.should eq("")
    {% end %}
  end

  it "corrects --input text using the library command" do
    server = ScriptedServer.new([
      ScriptedServer::Response.new(
        200,
        %({"improvements":[{"detected_source_language":"EN","text":"proton beam","target_language":"EN"}]}),
        {"Content-Type" => "application/json"},
      ),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "correct", "--input", "helo", "--from", "EN"],
        env: cli_test_env(server),
        output: stdout,
        error: stderr
      )
    ensure
      server.close
    end

    status.success?.should be_true
    stdout.to_s.should eq("proton beam\n")
    stderr.to_s.should_not contain("ERROR")
    server.requests.map { |request| {request.method, request.resource} }.should eq([
      {"POST", "/v2/write/correct"},
    ])
    server.requests.first.body.should contain(%("text":["helo"]))
    server.requests.first.body.should contain(%("target_lang":"en"))
  end

  it "corrects standard input to standard output" do
    server = ScriptedServer.new([
      ScriptedServer::Response.new(
        200,
        %({"improvements":[{"detected_source_language":"EN","text":"proton beam","target_language":"EN"}]}),
        {"Content-Type" => "application/json"},
      ),
    ])
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    begin
      status = Process.run(
        "crystal",
        ["run", "src/cli.cr", "--", "correct", "--from", "EN"],
        env: cli_test_env(server),
        input: IO::Memory.new("helo\n"),
        output: stdout,
        error: stderr
      )
    ensure
      server.close
    end

    status.success?.should be_true
    stdout.to_s.should eq("proton beam\n")
    stderr.to_s.should_not contain("ERROR")
    server.requests.map(&.resource).should eq(["/v2/write/correct"])
    server.requests.first.body.should contain(%q("text":["helo\n"]))
    server.requests.first.body.should contain(%("target_lang":"en"))
  end

  it "stores an uploaded document handle with owner-only permissions without printing its key" do
    server = ScriptedServer.new([
      ScriptedServer::Response.new(
        200,
        %({"document_id":"mock-document-id","document_key":"mock-document-key"}),
        {"Content-Type" => "application/json"},
      ),
    ])
    input = File.tempfile("deepl-cli-spec", ".txt")
    input.print("hello")
    input.close
    input_path = Path[input.path]
    handle_path = Path["#{input.path}.handle"]

    begin
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      status = Process.run(
        "crystal",
        [
          "run", "src/cli.cr", "--", "doc",
          "--upload-only", "--handle", handle_path.to_s,
          "--from", "EN",
          "--glossary-id", "glossary-1,glossary-2",
          "--watermark",
          input_path.to_s,
        ],
        env: cli_test_env(server).merge({"DEEPL_TARGET_LANG" => "JA"}),
        output: stdout,
        error: stderr
      )

      status.success?.should be_true
      # Windows exposes writable files as 0666: only OwnerWrite is effective
      # there, so its filesystem cannot report POSIX's owner-only 0600 mode.
      {% if flag?(:windows) %}
        File.info(handle_path).permissions.should eq(File::Permissions.new(0o666))
      {% else %}
        File.info(handle_path).permissions.should eq(File::Permissions.new(0o600))
      {% end %}
      File.read(handle_path).should contain("mock-document-key")
      stderr.to_s.should_not contain("mock-document-key")
      server.requests.map { |request| {request.method, request.resource} }.should eq([
        {"POST", "/v2/document"},
      ])
      request_body = server.requests.first.body
      request_body.should contain("name=\"target_lang\"\r\n\r\nJA\r\n")
      request_body.should contain("glossary_ids")
      request_body.should contain("glossary-1,glossary-2")
      request_body.should contain("enable_watermark")
      request_body.should contain("true")
    ensure
      server.close
      File.delete?(input_path)
      File.delete?(handle_path)
    end
  end
end

private def cli_test_env(server : ScriptedServer) : Process::Env
  {
    "DEEPL_AUTH_KEY"   => "cli-test-key",
    "DEEPL_SERVER_URL" => server.url,
    "NO_PROXY"         => "127.0.0.1,localhost",
    "no_proxy"         => "127.0.0.1,localhost",
  }
end
