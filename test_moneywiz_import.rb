#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative "moneywiz_import"
require "minitest/autorun"
require "stringio"
require "minitest/mock"
require "tmpdir"

class MoneyWizImportTest < Minitest::Test
  M = MoneyWizImport
  FakeReference = Struct.new(:accounts, :transactions, :category_paths) do
    def marker(id)
      transactions.select { |t| "#{t['description']} #{t['memo']}".include?("[#{id}]") }
    end
  end

  def setup
    @config = { "accounts" => { "GEL" => "Solo ლ" }, "match_days" => 5, "verification_seconds" => 0 }
    @account = { "pk" => 1, "gid" => "account-1", "name" => "Solo ლ", "currency" => "GEL", "archived" => false }
  end

  # Real bank IDs; the importer only treats a memo as its own marker in this form.
  MARKED_IDS = ["bog-v1-#{'a' * 64}-1", "bog-v1-#{'b' * 64}-1"].freeze

  def bank(id: "bank1", amount: -1000, date: "2026-09-01", **extra)
    { "id" => id, "account" => "Solo ლ", "currency" => "GEL", "cents" => amount, "occurred" => "#{date} 12:00:00", "posted" => date,
      "merchant" => "Shop, Tbilisi", "payee" => "Shop", "description" => "Bank description & details", "kind" => "Payment", "indistinguishable_count" => 1, "row" => 2 }.merge(extra.transform_keys(&:to_s))
  end

  def transaction(id: "app1", amount: -1000, date: "2026-09-01", **extra)
    { "gid" => id, "account" => "Solo ლ", "currency" => "GEL", "cents" => amount, "date" => date, "description" => "Groceries", "memo" => "", "payee" => "", "category" => "Groceries" }.merge(extra.transform_keys(&:to_s))
  end

  def plan(banks, transactions, ledger: {}, decisions: {}, categories: {}, rules: {})
    reference = FakeReference.new([@account], transactions, { 1 => "Groceries", 2 => "Cafe" })
    M::Planner.new(banks, reference, @config, ledger: ledger, decisions: decisions, categories: categories, rules: rules).build
  end

  def test_category_override_and_always_rule_beat_learning_and_declined_rule_does_not
    banks = (1..4).map { |i| bank(id: "b#{i}", amount: -1000 * i) }
    transactions = (1..3).map { |i| transaction(id: "t#{i}", amount: -1000 * i) }
    learned = plan(banks, transactions).last
    assert_equal %w[Groceries learned], [learned["category"], learned["category_source"]]
    ruled = plan(banks, transactions, rules: { "shop" => { "category" => "Cafe", "always" => true } }).last
    assert_equal %w[Cafe rule], [ruled["category"], ruled["category_source"]]
    declined = plan(banks, transactions, rules: { "shop" => { "category" => "Cafe", "always" => false } }).last
    assert_equal "Groceries", declined["category"]
    explicit = plan(banks, transactions, categories: { "b4" => "Cafe" }, rules: { "shop" => { "category" => "Groceries", "always" => true } }).last
    assert_equal %w[Cafe decision], [explicit["category"], explicit["category_source"]]
    uncategorized = plan(banks, transactions, categories: { "b4" => nil }).last
    assert_nil uncategorized["category"]
    assert_equal "decision", uncategorized["category_source"]
    assert_includes M.url(plan([bank(id: "b9")], [], categories: { "b9" => "Cafe" }).first), "category=Cafe"
    assert_raises(M::Error) { plan(banks, transactions, categories: { "b4" => "Unknown" }) }
    assert_raises(M::Error) { plan(banks, transactions, rules: { "shop" => { "category" => "Cafe" } }) }
  end

  def test_decision_file_carries_overrides_and_rules
    Dir.mktmpdir do |dir|
      source = File.join(dir, "s.xlsx")
      File.write(source, "x")
      sources = [{ "path" => source, "sha256" => Digest::SHA256.file(source).hexdigest }]
      path = File.join(dir, "d.json")
      File.write(path, JSON.generate("type" => "moneywiz-decisions", "version" => 1, "source_hashes" => [sources.first["sha256"]],
                                     "decisions" => { "b1" => { "action" => "skip" } }, "category_overrides" => { "b2" => "Cafe", "b3" => nil },
                                     "merchant_rules" => { "nikora" => { "category" => "Groceries", "always" => true }, "wolt" => { "category" => "Cafe", "always" => false } }))
      file = M::CLI.read_decision_file(path, sources)
      assert_equal({ "b1" => { "action" => "skip" } }, file["decisions"])
      assert_equal({ "b2" => "Cafe", "b3" => nil }, file["category_overrides"])
      assert_equal false, file.dig("merchant_rules", "wolt", "always")
      assert_equal file["decisions"], M::CLI.read_decisions(path, sources)
      File.write(path, JSON.generate("b1" => { "action" => "defer" }))
      assert_equal({}, M::CLI.read_decision_file(path, sources)["merchant_rules"])
      File.write(path, JSON.generate("type" => "moneywiz-decisions", "version" => 1, "source_hashes" => [sources.first["sha256"]], "decisions" => {}, "merchant_rules" => { "nikora" => { "category" => "" , "always" => true } }))
      assert_raises(M::Error) { M::CLI.read_decision_file(path, sources) }
    end
  end

  def test_exact_money_and_escaped_url
    assert_equal 100000, M.cents("1,000.00")
    assert_equal "-0.26", M.money(-26)
    entry = bank(description: "Café + bread & 50% [x]", payee: "Café & Co", status: "new")
    url = M.url(entry)
    params = URI.decode_www_form(URI(url).query).to_h
    assert_equal "Soloლ", params["account"]
    assert_equal "10.00", params["amount"]
    assert_equal "true", params["save"]
    # Only the merchant name and the marker reach MoneyWiz, not the bank's full text.
    assert_equal "Café & Co", params["description"]
    assert_equal "[bank1]", params["memo"]
    refute_includes url, "bread"
    refute params.key?("category")
    refute_includes url, "+"
  end

  def test_listed_merchants_get_a_payee_instead_of_a_description
    @config["payees"] = { "Bolt Taxi" => " Bolt Taxi " }
    entries = plan([bank(id: "b1", merchant: "BOLT TAXI, Tbilisi, 142 beliashvili str", payee: "BOLT TAXI"),
                    bank(id: "b2", merchant: "Nikora, Tbilisi", payee: "Nikora"),
                    bank(id: "b3", kind: "Outgoing Transfer", payee: "Outgoing Transfer", merchant: "bolt taxi, x")], [])
    assert_equal "Bolt Taxi", entries[0]["moneywiz_payee"]
    refute entries[1].key?("moneywiz_payee")
    refute entries[2].key?("moneywiz_payee"), "only purchases get payees"
    params = URI.decode_www_form(URI(M.url(entries[0].merge("status" => "new"))).query).to_h
    assert_equal "Bolt Taxi", params["payee"]
    refute params.key?("description")
    assert_equal "[b1]", params["memo"]
    plain = URI.decode_www_form(URI(M.url(entries[1].merge("status" => "new"))).query).to_h
    assert_equal "Nikora", plain["description"]
    refute plain.key?("payee")
    assert_raises(M::Error) { M.validate_payees("bolt taxi" => "") }
    assert_raises(M::Error) { M.validate_payees(["bolt taxi"]) }
  end

  def test_title_and_posting_date_can_differ
    result = plan([bank(posted: "2026-09-04")], [transaction(date: "2026-08-31", description: "Something else")])
    assert_equal "existing", result.first["status"]
  end

  def test_account_currency_and_sign_are_not_interchangeable
    assert_equal %w[review new new], [transaction(account: "Cash"), transaction(currency: "USD"), transaction(amount: 1000)].map { |t| plan([bank], [t]).first["status"] },
                 "another account of the same currency is a lookalike, never a match"
  end

  def test_nearest_repeated_amounts_match_one_to_one
    entries = plan([bank(id: "a", date: "2026-09-01"), bank(id: "b", date: "2026-09-03")], [transaction(id: "x", date: "2026-09-01"), transaction(id: "y", date: "2026-09-03")])
    assert_equal %w[x y], entries.map { |e| e["match_gid"] }
  end

  def test_tied_candidates_and_competing_rows_remain_review
    assert_equal "review", plan([bank], [transaction(id: "a"), transaction(id: "b")]).first["status"]
    entries = plan([bank(id: "a"), bank(id: "b")], [transaction])
    assert entries.all? { |e| e["status"] == "review" }
  end

  def test_another_amount_is_new_even_when_the_title_names_the_merchant
    assert_equal "new", plan([bank(amount: -1560)], [transaction(amount: -1620, description: "Taxi")]).first["status"]
    titled = plan([bank(amount: -1560)], [transaction(amount: -1620, description: "Shop lunch")]).first
    assert_equal "new", titled["status"]
    assert_empty titled["candidates"]
    assert_equal "new", plan([bank(amount: -1560)], [transaction(amount: -1620, payee: "SHOP")]).first["status"]
  end

  def test_aggregated_bank_rows_are_not_new
    result = plan([bank(id: "base", amount: -1749), bank(id: "fee", amount: -26)], [transaction(amount: -1775)])
    assert result.all? { |e| e["status"] == "review" && e["reason"].include?("combined") }
  end

  def test_split_app_entries_are_not_new
    result = plan([bank(amount: -5000)], [transaction(id: "a", amount: -2000), transaction(id: "b", amount: -3000)])
    assert_equal "review", result.first["status"]
    assert_includes result.first["reason"], "split"
  end

  def test_non_purchases_are_created_uncategorized_and_titled_by_kind
    %w[FX Withdrawal Income].each do |kind|
      entry = plan([bank(kind: kind, payee: kind, merchant: "Shop, Tbilisi")], [], rules: { "shop" => { "category" => "Cafe", "always" => true } }).first
      assert_equal "new", entry["status"]
      assert_nil entry["category"], "no rule or learned category applies to #{kind}"
    end
    entry = plan([bank(kind: "Incoming Transfer", payee: "Incoming Transfer", merchant: nil, amount: 1000)], [], decisions: { "bank1" => { "action" => "new" } }).first
    url = M.url(entry)
    assert url.start_with?("moneywiz://income?")
    assert_includes url, "description=Incoming%20Transfer"
    refute_includes url, "category="
    chosen = plan([bank(kind: "FX")], [], decisions: { "bank1" => { "action" => "new" } }, categories: { "bank1" => "Cafe" }).first
    assert_equal "Cafe", chosen["category"], "an explicit per-row choice still applies"
    assert_raises(M::Error) { plan([bank(kind: "FX")], [], decisions: { "bank1" => { "action" => "new", "operation" => "income" } }) }
  end

  def test_transfers_are_created_without_a_memo_marker
    transfer = plan([bank(kind: "Outgoing Transfer", payee: "Outgoing Transfer", merchant: nil)], [], decisions: { "bank1" => { "action" => "new" } }).first
    refute_includes M.url(transfer), "memo=", "a title MoneyWiz shows as a transfer stays clean"
    assert_nil M.memo(transfer)
    %w[FX Income Withdrawal].each do |kind|
      other = plan([bank(kind: kind, payee: kind, merchant: nil)], [], decisions: { "bank1" => { "action" => "new" } }).first
      assert_includes M.url(other), "memo=%5Bbank1%5D", "#{kind} is not titled as a transfer and keeps its marker"
    end
    purchase = plan([bank], [], decisions: { "bank1" => { "action" => "new" } }).first
    assert_includes M.url(purchase), "memo=%5Bbank1%5D"
  end

  def test_applying_a_transfer_records_it_without_a_gid_and_never_repeats_it
    transfer = bank(kind: "Outgoing Transfer", payee: "Outgoing Transfer", merchant: nil)
    with_fake_application(banks: [transfer]) do |dir, plan, calls, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      plan = plan.merge("entries" => [transfer.merge("status" => "new")])
      capture_io { runner.apply(plan); runner.apply(plan) }
      assert_equal 1, calls.size, "the ledger alone keeps it from being sent twice"
      refute_includes calls.first, "memo="
      assert_equal({ "status" => "imported", "gid" => "created-1" }, runner.ledger["bank1"], "found as the one new record that fits")
      # Even once that record is edited away, the ledger keeps the row off New.
      entry = plan([transfer], [], ledger: runner.ledger).first
      assert_equal "existing", entry["status"]
    end
  end

  # Seen applying Report-2026-10-31: a +500 incoming transfer was sent unmarked,
  # and the recheck before the next day's +500 cash deposit took the transfer's
  # fresh, unclaimed record for that deposit's possible duplicate and stopped.
  def test_record_of_an_unmarked_send_is_claimed_before_the_next_row_is_rechecked
    transfer = bank(kind: "Outgoing Transfer", payee: "Outgoing Transfer", merchant: nil, amount: -50_000)
    # A verified row in between refreshes the snapshot the next recheck reads.
    fee = bank(id: "bank2", amount: -4500)
    deposit = bank(id: "bank3", amount: -50_000, date: "2026-09-02", payee: "Cash", merchant: "Cash, Tbilisi")
    with_fake_application(banks: [transfer, fee, deposit]) do |dir, plan, calls, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      plan = plan.merge("entries" => [transfer, fee, deposit].map { |e| e.merge("status" => "new") })
      out, = capture_io { runner.apply(plan) }
      assert_equal 3, calls.size
      assert_equal %w[created-1 created-2 created-3], %w[bank1 bank2 bank3].map { |id| runner.ledger.dig(id, "gid") }
      refute_includes out, "not verified"
    end
  end

  def test_unmarked_send_without_a_single_fitting_new_record_keeps_its_reservation
    transfer = bank(kind: "Outgoing Transfer", payee: "Outgoing Transfer", merchant: nil)
    with_fake_application(banks: [transfer]) do |dir, plan, calls, snapshots, _|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: ->(url) { calls << url })
      error = assert_raises(M::Error) { runner.apply(plan.merge("entries" => [transfer.merge("status" => "new")])) }
      assert_includes error.message, "Save unconfirmed"
      assert_equal "dispatching", runner.ledger.dig("bank1", "status")
    end
  end

  def test_interrupted_dispatch_never_retries_even_with_old_new_decision
    entry = plan([bank], [], ledger: { "bank1" => { "status" => "dispatching" } }, decisions: { "bank1" => { "action" => "new" } }).first
    assert_equal "review", entry["status"]
    assert_includes entry["reason"], "never automatically retry"
  end

  def test_marker_recovers_after_lost_ledger_and_survives_edits_and_copies
    assert_equal "existing", plan([bank], [transaction(memo: "[bank1]")]).first["status"]
    # Dates get corrected in MoneyWiz; account and amount still identify the record.
    assert_equal "existing", plan([bank], [transaction(memo: "[bank1]", date: "2026-08-20")]).first["status"]
    # Converting a record into a transfer leaves the memo on both legs; only one is this row.
    legs = [transaction(id: "out", amount: -1000, memo: "[bank1]"), transaction(id: "in", amount: 2600, memo: "[bank1]")]
    assert_equal ["existing", "out"], plan([bank], legs).first.values_at("status", "match_gid")
    # Nothing tells two equally plausible copies apart.
    assert_equal "review", plan([bank], [transaction(id: "a", memo: "[bank1]"), transaction(id: "b", memo: "[bank1]")]).first["status"]
    conflicting = plan([bank], [transaction(memo: "[bank1]", amount: -4200)]).first
    assert_equal "review", conflicting["status"]
    assert_includes conflicting["reason"], "marker conflicts"
  end

  def test_imported_row_stays_existing_after_its_record_is_edited_or_removed
    ledger = { "bank1" => { "status" => "imported", "gid" => "gone" } }
    entry = plan([bank], [], ledger: ledger).first
    assert_equal "existing", entry["status"], "never propose a row this importer already created"
    assert_includes entry["reason"], "edited or removed"
    assert_nil entry["match_gid"]
    edited = plan([bank], [transaction(id: "gone", amount: -2400)], ledger: ledger).first
    assert_equal "existing", edited["status"]
    # A row still awaiting confirmation is a different matter and stays on review.
    dispatching = plan([bank], [], ledger: { "bank1" => { "status" => "dispatching" } }).first
    assert_equal "review", dispatching["status"]
    matched_gone = plan([bank], [], ledger: { "bank1" => { "status" => "matched", "gid" => "gone" } }).first
    assert_equal "review", matched_gone["status"]
  end

  def test_entry_carrying_a_copied_marker_still_matches_its_own_bank_row
    first, second = MARKED_IDS
    # The user duplicated an imported record, so an entry of another amount inherited its memo.
    copy = transaction(id: "copy", amount: -2500, memo: "[#{first}]")
    entries = plan([bank(id: first), bank(id: second, amount: -2500)], [transaction(memo: "[#{first}]"), copy])
    assert_equal %w[existing existing], entries.map { |e| e["status"] }
    assert_equal %w[app1 copy], entries.map { |e| e["match_gid"] }
    # A marker whose row is absent from this statement keeps its record from a
    # match, but not from the last lookalike check.
    foreign = plan([bank(id: second, amount: -2500)], [transaction(id: "copy", amount: -2500, memo: "[#{first}]")]).first
    assert_equal "review", foreign["status"]
    refute foreign.key?("match_gid")
  end

  def test_identical_rows_never_silently_collapse
    result = plan([bank(indistinguishable_count: 2)], [])
    assert_equal "review", result.first["status"]
    assert_raises(M::Error) { plan([bank(indistinguishable_count: 2)], [], decisions: { "bank1" => { "action" => "new" } }) }
  end

  def test_deferring_new_record_excludes_it_from_apply_and_retains_base_status
    entry = plan([bank], [], decisions: { "bank1" => { "action" => "defer" } }).first
    assert_equal "new", entry["base_status"]
    assert_equal "review", entry["status"]
    refute entry["decision_locked"]
    assert_raises(M::Error) { M.url(entry) }
  end

  def test_conflicting_manual_mappings_are_rejected
    result = plan([bank(id: "a"), bank(id: "b")], [transaction], decisions: { "a" => { "action" => "match", "gid" => "app1" }, "b" => { "action" => "match", "gid" => "app1" } })
    assert result.all? { |e| e["status"] == "review" }
  end

  def test_transactions_claimed_by_other_rows_are_never_candidates
    # Same merchant, same day, same amount: t1 was created for bank1 moments ago.
    marker_id = "bog-v1-#{'a' * 64}-1"
    created = transaction(id: "t1", description: "Shop", memo: "[#{marker_id}]")
    entries = plan([bank(id: marker_id), bank(id: "bank2")], [created])
    assert_equal %w[existing new], entries.map { |e| e["status"] }
    assert_equal "import marker", entries.first["reason"]
    # Same through the ledger without a marker (older manual match).
    # The lookalike check still shows it, for review rather than a match.
    entries = plan([bank(id: "bank2")], [transaction(id: "t1")], ledger: { "other" => { "status" => "matched", "gid" => "t1" } })
    assert_equal "review", entries.first["status"]
    refute entries.first.key?("match_gid")
    # A transaction exact-matched to another bank row in this same run is spoken for
    # too, even though the ledger learns about it only after apply.
    entries = plan([bank(id: "bank1"), bank(id: "bank2", amount: -1050)], [transaction(id: "t1", description: "Shop")])
    assert_equal %w[existing new], entries.map { |e| e["status"] }
    assert_empty entries.last["candidates"]
  end

  def test_category_learning_requires_repeated_consistent_examples
    banks = (1..4).map { |i| bank(id: "b#{i}", amount: -1000 * i) }
    transactions = (1..3).map { |i| transaction(id: "t#{i}", amount: -1000 * i) }
    assert_equal "Groceries", plan(banks, transactions).last["category"]
    transactions.last["category"] = "Cafe"
    assert_nil plan(banks, transactions).last["category"]
  end

  def test_snapshot_includes_wal_and_leaves_source_unchanged
    Dir.mktmpdir do |dir|
      path = File.join(dir, "live.sqlite")
      db = SQLite3::Database.new(path)
      db.execute("PRAGMA journal_mode=WAL")
      db.execute("CREATE TABLE entries (name TEXT)")
      db.execute("INSERT INTO entries VALUES ('committed in WAL')")
      before = [path, "#{path}-wal"].map { |p| Digest::SHA256.file(p).hexdigest }
      copy = M::Snapshot.take(path, directory: File.join(dir, "backups"))
      reader = SQLite3::Database.new(copy, readonly: true)
      assert_equal "committed in WAL", reader.get_first_value("SELECT name FROM entries")
      assert_equal before, [path, "#{path}-wal"].map { |p| Digest::SHA256.file(p).hexdigest }
      reader.close
      db.close
      # Read-only opens of the copy leave no -wal/-shm files behind.
      assert_equal [File.basename(copy)], Dir.children(File.join(dir, "backups"))
    end
  end

  def test_prune_keeps_newest_backups_and_removes_orphaned_journals
    Dir.mktmpdir do |dir|
      names = %w[20260901T000000-aaaaaaaaaa 20260902T000000-bbbbbbbbbb 20260903T000000-cccccccccc]
      names.each { |n| File.write(File.join(dir, "#{n}.sqlite"), "") }
      File.write(File.join(dir, "20260801T000000-dddddddddd.sqlite-wal"), "")
      File.write(File.join(dir, "20260801T000000-dddddddddd.sqlite-shm"), "")
      File.write(File.join(dir, "notes.txt"), "unrelated")
      M::Snapshot.prune(dir, keep: 2)
      assert_equal %w[20260902T000000-bbbbbbbbbb.sqlite 20260903T000000-cccccccccc.sqlite notes.txt], Dir.children(dir).sort
      M::Snapshot.prune(dir, keep: 5)
      assert_equal 3, Dir.children(dir).size
      assert_raises(M::Error) { M::Snapshot.prune(dir, keep: 0) }
    end
  end

  def test_find_decisions_prefers_run_folder_then_adopts_a_matching_stray
    Dir.mktmpdir do |dir|
      run, docs = File.join(dir, "run"), File.join(dir, "Documents")
      FileUtils.mkdir_p(run)
      FileUtils.mkdir_p(docs)
      plan = { "id" => "abc" }
      assert_nil M::CLI.adopt_decisions(M::CLI.find_decisions(plan, run, search: [docs]), run)
      File.write(File.join(docs, "decisions.json"), JSON.generate("type" => "moneywiz-decisions", "plan_id" => "abc", "decisions" => {}))
      File.write(File.join(docs, "other.json"), JSON.generate("plan_id" => "zzz"))
      File.write(File.join(docs, "broken.json"), "{")
      found = capture_io { @found = M::CLI.adopt_decisions(M::CLI.find_decisions(plan, run, search: [docs]), run) }
      assert_equal File.join(run, "decisions.json"), @found
      assert_includes found.last, "Adopting"
      refute File.exist?(File.join(docs, "decisions.json")), "the stray file is moved, not copied"
      assert_equal File.join(run, "decisions.json"), M::CLI.adopt_decisions(M::CLI.find_decisions(plan, run, search: [docs]), run)
      # A newer export beside an adopted copy is the reviewer's latest word and replaces it.
      later = File.join(docs, "again.json")
      File.write(later, JSON.generate("plan_id" => "abc", "decisions" => { "b1" => { "action" => "skip" } }))
      File.utime(Time.now + 60, Time.now + 60, later)
      assert_equal later, M::CLI.find_decisions(plan, run, search: [docs])
      assert_equal later, M::CLI.find_decisions(plan, run, search: [docs], beside: false), "beside: false still sees the stray"
      found = capture_io { @found = M::CLI.adopt_decisions(M::CLI.find_decisions(plan, run, search: [docs]), run) }
      assert_includes found.last, "replacing"
      assert_equal File.join(run, "decisions.json"), @found
      assert_includes File.read(@found), "skip"
      assert_nil M::CLI.find_decisions(plan, run, search: [docs], beside: false), "an adopted copy is not a Documents file"
      File.write(File.join(docs, "a.json"), JSON.generate("plan_id" => "abc"))
      File.write(File.join(docs, "b.json"), JSON.generate("plan_id" => "abc"))
      FileUtils.rm(File.join(run, "decisions.json"))
      assert_raises(M::Error) { M::CLI.adopt_decisions(M::CLI.find_decisions(plan, run, search: [docs]), run) }
    end
  end

  def test_latest_report_prefers_newest_statement_date_then_newest_file
    Dir.mktmpdir do |dir|
      assert_nil M::CLI.latest_report(dir)
      assert_nil M::CLI.latest_report(File.join(dir, "missing"))
      %w[Report-2026-09-06.xlsx other.xlsx Report-2026-09-26.xlsx notes.txt].each { |name| File.write(File.join(dir, name), name) }
      assert_equal File.join(dir, "Report-2026-09-26.xlsx"), M::CLI.latest_report(dir)
      repeat = File.join(dir, "Report-2026-09-26 (1).xlsx")
      File.write(repeat, "again")
      File.utime(Time.now + 60, Time.now + 60, repeat)
      assert_equal repeat, M::CLI.latest_report(dir), "a repeated download of the same day is newer"
    end
  end

  def test_auto_offers_import_then_apply_once_a_decisions_file_exists
    Dir.mktmpdir do |dir|
      downloads, docs, imports = File.join(dir, "Downloads"), File.join(dir, "Documents"), File.join(dir, "imports")
      [downloads, docs, imports].each { |d| FileUtils.mkdir_p(d) }
      auto = ->(answers) { $stdin = StringIO.new(answers); capture_io { @result = M::CLI.auto(downloads: downloads, imports: imports, search: [docs], ibank: File.join(dir, "ibank")) }.first }
      assert_raises(M::Error) { auto.call("y\n") }
      report = File.join(downloads, "Report-2026-09-26.xlsx")
      File.write(report, "statement")
      out = auto.call("n\n")
      assert_nil @result
      assert_includes out, "No plan exists"
      auto.call("yes\n")
      assert_equal ["import", [report]], @result
      auto.call("")
      assert_nil @result, "EOF counts as no"

      sha = Digest::SHA256.file(report).hexdigest
      run = File.join(imports, "20260926T100000-abc123")
      FileUtils.mkdir_p(run)
      plan = { "id" => "abc123", "created_at" => "2026-09-26T10:00:00Z", "sources" => [{ "path" => report, "sha256" => sha }], "summary" => { "new" => 2, "review" => 3 } }
      File.write(File.join(run, "plan.json"), JSON.generate(plan))
      other = File.join(imports, "20260901T000000-000000")
      FileUtils.mkdir_p(other)
      File.write(File.join(other, "plan.json"), JSON.generate(plan.merge("id" => "old", "sources" => [{ "path" => "x", "sha256" => "0" * 64 }])))
      out = auto.call("y\n")
      assert_equal ["review", [File.join(run, "plan.json")]], @result
      assert_includes out, "No decisions file"
      auto.call("n\ny\n")
      assert_equal ["import", [report]], @result
      auto.call("n\nn\n")
      assert_nil @result

      File.write(File.join(docs, "moneywiz-decisions-abc123.json"), JSON.generate("type" => "moneywiz-decisions", "version" => 1, "plan_id" => "abc123", "source_hashes" => [sha], "decisions" => { "b1" => { "action" => "skip" } }))
      out = auto.call("y\n")
      assert_equal ["apply", [File.join(run, "plan.json")]], @result
      assert_includes out, "1 decisions"
      assert_includes out, "2 new, 3 need review"
      assert File.exist?(File.join(docs, "moneywiz-decisions-abc123.json")), "asking does not move the export"
      auto.call("n\n")
      assert_nil @result

      # A successful apply adopts the export beside the plan; that copy means "done", not "apply again".
      FileUtils.mv(File.join(docs, "moneywiz-decisions-abc123.json"), File.join(run, "decisions.json"))
      out = auto.call("y\n")
      assert_equal ["import", [report]], @result
      assert_includes out, "were applied on"
      refute_includes out, "Reopen"
      auto.call("n\n")
      assert_nil @result
      # A fresh export after that offers apply again.
      File.write(File.join(docs, "moneywiz-decisions-abc123.json"), JSON.generate("type" => "moneywiz-decisions", "version" => 1, "plan_id" => "abc123", "source_hashes" => [sha], "decisions" => {}))
      auto.call("y\n")
      assert_equal ["apply", [File.join(run, "plan.json")]], @result
    ensure
      $stdin = STDIN
    end
  end

  def test_lock_prevents_concurrent_importers_and_ledger_is_durable
    Dir.mktmpdir do |dir|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"))
      runner.with_lock do
        runner.save("bank1" => { "status" => "dispatching" })
        assert_equal "dispatching", runner.ledger.dig("bank1", "status")
        assert_raises(M::Error) { runner.with_lock {} }
      end
    end
  end

  def test_real_overlapping_exports_and_fx_detection
    files = ["Report-2026-09-06.xlsx", "Report-2026-09-06 (wider).xlsx"].map { |p| File.join(__dir__, p) }
    skip "Private sample exports not present" unless files.all? { |p| File.exist?(p) }
    first = M::CLI.load_bank(files.first(1))
    both = M::CLI.load_bank(files)
    assert_equal first.map { |e| e["id"] }, both.map { |e| e["id"] }
    assert_equal 488, both.size
    assert both.any? { |e| e["kind"] == "FX" && e["description"].start_with?("Payment") }
    transfers = both.reject { |e| e["kind"] == "Payment" }
    refute_empty transfers
    assert transfers.all? { |e| e["payee"] == e["kind"] }, "non-purchases are titled by their bank row type"
    assert transfers.any? { |e| e["kind"].end_with?("Transfer") && e["counterparty"] }
    assert both.any? { |e| e["bank_payment_code"] }
  end

  def ibank_row(entry_id, amount:, nomination:, account: "501", status: "P", **extra)
    { "entryId" => entry_id, "accountKey" => account, "status" => status, "ccy" => "GEL", "amount" => (-BigDecimal(amount)).to_s("F"),
      "oppositeAmount" => amount, "operationDate" => "2026-12-05T00:00:00", "postDate" => "2026-12-07T00:00:00",
      "nomination" => " #{nomination}", "operationTitle" => "Title" }.merge(extra.transform_keys(&:to_s))
  end

  def ibank_file(dir, rows, name: "statements-2026-12-10.json")
    File.join(dir, name).tap do |path|
      File.write(path, JSON.generate("type" => "bog-ibank-statements", "version" => 1, "accounts" => [{ "key" => "777", "name" => "Contract", "currency" => "GEL" }], "rows" => rows))
    end
  end

  def test_deposit_interest_is_titled_by_the_deposit_and_gets_the_interest_category
    Dir.mktmpdir do |dir|
      interest = ibank_row("10", amount: "449.09", nomination: "Income - Amount GEL449.09; Interest payment", operationTitle: "My Deposit",
                           entryGroupDValue: "text.entry.group.name.Interest.Accrue")
      row = M::IbankStatement.new(ibank_file(dir, [interest])).transactions.first
      assert_equal ["Interest", "My Deposit", "My Deposit", 44909], row.values_at("kind", "payee", "merchant", "cents")
      @config = @config.merge("interest_category" => "Groceries", "ibank_accounts" => { "501" => "Solo ლ" })
      entry = plan([row], []).first
      assert_equal ["new", "Groceries", "config"], entry.values_at("status", "category", "category_source")
      assert_includes M.url(entry), "description=My%20Deposit"
      assert_includes M.url(entry), "moneywiz://income?"
      ruled = plan([row], [], rules: { "my deposit" => { "category" => "Cafe", "always" => true } }).first
      assert_equal %w[Cafe rule], ruled.values_at("category", "category_source")
      existing = plan([row], [transaction(amount: 44909, date: row["occurred"][0, 10], description: "My Deposit", category: "Groceries")]).first
      assert_equal "existing", existing["status"]
    end
  end

  def test_ibank_download_uses_bank_entry_ids_and_includes_unposted_operations
    Dir.mktmpdir do |dir|
      card = "Payment - Amount: GEL29.70; Merchant: nikora, Tbilisi, 43, shartava st; MCC:5411; Date: 04/12/2026 21:26; Card No: ****0952"
      path = ibank_file(dir, [
        ibank_row("101", amount: "-29.7", nomination: card),
        ibank_row("102", amount: "-29.7", nomination: card),
        ibank_row("103", amount: "-51.31", nomination: "Payment - Amount GEL51.31; Payment, 05/12/2026 , payment service, TELMICO, payment code - 2112", operationTitle: "TELMICO"),
        ibank_row("104", amount: "100.0", nomination: "Incoming Transfer - Amount: GEL100.00; Sender: Someone; Account: X", account: "777"),
        ibank_row("105", amount: "-5", nomination: card, status: "A")
      ])
      statement = M::IbankStatement.new(path)
      first, second, utility, transfer, unposted = statement.transactions
      assert_equal %w[bog-v2-101 bog-v2-102 bog-v2-103 bog-v2-104 bog-v2-105], statement.transactions.map { |t| t["id"] }
      assert_equal [-500, "A"], unposted.values_at("cents", "bank_status")
      assert_equal [-2970, "2026-12-04 21:26:00", "2026-12-07", "nikora", "Payment", "501"], first.values_at("cents", "occurred", "posted", "payee", "kind", "account_key")
      assert_equal [1, 1], [first, second].map { |t| t["indistinguishable_count"] }, "equal purchases are told apart by entry ID"
      assert_equal ["TELMICO", "2026-12-05 12:00:00", "2112"], utility.values_at("payee", "occurred", "bank_payment_code")
      assert_equal [10_000, "Incoming Transfer", "Someone", "Contract GEL"], transfer.values_at("cents", "kind", "counterparty", "bank_account")

      assert_equal 5, M::CLI.load_bank([path]).size
      assert_raises(M::Error) { M::CLI.load_bank([path, File.join(dir, "Report-2026-12-10.xlsx")]) }
      assert_raises(M::Error) { M::IbankStatement.new(ibank_file(dir, [ibank_row("101", amount: "-1", nomination: card)] * 2, name: "twice.json")) }
      assert_raises(M::Error) { M::IbankStatement.new(File.join(dir, "missing-rows.json").tap { |p| File.write(p, "{}") }) }
    end
  end

  def test_ibank_rows_are_mapped_by_bank_account_not_by_currency
    @config["ibank_accounts"] = { "501" => "Solo ლ" }
    mapped = bank(id: "bog-v2-1", account: nil, account_key: "501", bank_account: "Universe GEL")
    other = bank(id: "bog-v2-2", account: nil, account_key: "777", bank_account: "Contract GEL", amount: -2000)
    entries = plan([mapped, other], [transaction])
    assert_equal ["existing", "Solo ლ"], entries[0].values_at("status", "account")
    assert_equal ["review", nil], entries[1].values_at("status", "account")
    assert_includes entries[1]["reason"], "Contract GEL (key 777)"
    @config["ibank_accounts"]["777"] = "Missing account"
    assert_raises(M::Error) { plan([mapped, other], [transaction]) }
  end

  def test_transfer_between_bank_accounts_of_one_moneywiz_account_is_skipped
    @config["ibank_accounts"] = { "501" => "Solo ლ", "777" => "Solo ლ" }
    leg = ->(id, key, amount, doc) { bank(id: id, account: nil, account_key: key, amount: amount, doc_key: doc, kind: "Outgoing Transfer", merchant: nil, payee: "Transfer") }
    out, into = leg.call("bog-v2-1", "777", -5000, "d1"), leg.call("bog-v2-2", "501", 5000, "d1")
    outside, purchase = leg.call("bog-v2-3", "501", -5000, "d2"), bank(id: "bog-v2-4", account: nil, account_key: "501", amount: -5000, doc_key: "d3")
    entries = plan([out, into, outside, purchase], [transaction(amount: -5000)])
    assert_equal %w[skip skip], entries.first(2).map { |e| e["status"] }
    assert_includes entries[0]["reason"], "one MoneyWiz account"
    assert_empty entries[0]["candidates"], "a skipped leg does not take a record another row may need"
    refute_includes entries.last(2).map { |e| e["status"] }, "skip"
    same_account = [leg.call("bog-v2-5", "501", -700, "d4"), leg.call("bog-v2-6", "501", 700, "d4")]
    refute_includes plan(same_account, []).map { |e| e["status"] }, "skip", "a reversal on one bank account is not a transfer"
  end

  def test_ibank_marker_claims_its_record_like_a_statement_marker
    marked = transaction(id: "app1", memo: "[bog-v2-900]")
    assert_equal "review", plan([bank(id: "bog-v2-1")], [marked]).first["status"], "a record made for another operation is no match, only a lookalike"
    assert_equal ["existing", "import marker"], plan([bank(id: "bog-v2-900")], [marked]).first.values_at("status", "reason")
  end

  def test_auto_takes_the_newest_of_statement_and_ibank_download_and_fetch_script_overlaps
    Dir.mktmpdir do |dir|
      downloads, ibank, imports = File.join(dir, "Downloads"), File.join(dir, "ibank"), File.join(dir, "imports")
      [downloads, ibank, imports].each { |d| FileUtils.mkdir_p(d) }
      first = File.read(M::CLI.fetch_script(nil, directory: ibank).first)
      assert_includes first, '.test("__FROM__")', "with no earlier download the script picks its own 30 days"
      report = File.join(downloads, "Report-2026-11-27.xlsx")
      File.write(report, "statement")
      older, newer = ibank_file(ibank, [], name: "statements-2026-12-01.json"), ibank_file(ibank, [], name: "statements-2026-12-10.json")
      File.write(File.join(ibank, "fetch.js"), "ignored")
      assert_equal newer, M::CLI.latest_ibank(ibank)
      auto = ->(answers) { $stdin = StringIO.new(answers); capture_io { @result = M::CLI.auto(downloads: downloads, imports: imports, search: [], ibank: ibank) } }
      File.utime(Time.now, Time.now - 60, report)
      auto.call("y\n")
      assert_equal ["import", [newer]], @result
      File.utime(Time.now, Time.now + 60, report)
      auto.call("y\n")
      assert_equal ["import", [report]], @result

      script, output = M::CLI.fetch_script(nil, directory: ibank, today: Date.new(2026, 12, 20))
      assert_equal File.join(ibank, "statements-2026-12-20.json"), output
      source = File.read(script)
      assert_includes source, '? "2026-11-26" :'
      refute_includes source, "__"
      assert_includes File.read(M::CLI.fetch_script("2026-12-15", directory: ibank, today: Date.new(2026, 12, 20)).first), '? "2026-12-15" :'
      assert_raises(M::Error) { M::CLI.fetch_script("2026-12-21", directory: ibank, today: Date.new(2026, 12, 20)) }
      ibank_file(ibank, [ibank_row("1", amount: "-5", nomination: "Payment - old hold", status: "F", operationDate: "2026-11-20T00:00:00")], name: "statements-2026-12-10.json")
      assert_includes File.read(M::CLI.fetch_script(nil, directory: ibank, today: Date.new(2026, 12, 20)).first), '? "2026-11-20" :'
      assert_equal older, older.tap { File.delete(newer) }.then { M::CLI.latest_ibank(ibank) }
    ensure
      $stdin = STDIN
    end
  end

  def test_row_imported_unposted_is_marked_and_its_date_is_checked_on_later_imports
    with_fake_application(banks: [bank(bank_status: "A")]) do |dir, plan, _, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      capture_io { runner.apply(plan) }
      assert_equal({ "date" => "2026-09-01" }, runner.ledger.dig("bank1", "unposted"))
    end
    ledger = { "bank1" => { "status" => "imported", "gid" => "app1", "unposted" => { "date" => "2026-09-01" } } }
    same = plan([bank(bank_status: "P")], [transaction], ledger: ledger).first
    assert_equal({ "was" => "2026-09-01", "moved" => false }, same["date_check"])
    moved = plan([bank(date: "2026-09-02", bank_status: "P")], [transaction], ledger: ledger).first
    assert_equal ["existing", { "was" => "2026-09-01", "moved" => true }], moved.values_at("status", "date_check")
    refute plan([bank], [transaction], ledger: { "bank1" => { "status" => "imported", "gid" => "app1" } }).first.key?("date_check")
  end

  def test_unposted_rows_the_bank_no_longer_lists_are_reported_within_the_download_range
    reference = FakeReference.new([@account], [transaction], {})
    ledger = { "bog-v2-1" => { "status" => "imported", "gid" => "app1", "unposted" => { "date" => "2026-09-03" } },
               "bog-v2-2" => { "status" => "imported", "gid" => "app2", "unposted" => { "date" => "2026-08-20" } },
               "bog-v2-3" => { "status" => "imported", "gid" => "app3", "unposted" => { "date" => "2026-09-01" } },
               "bog-v2-4" => { "status" => "imported", "gid" => "app4" } }
    gone = M::CLI.unposted_gone([bank(id: "bog-v2-3"), bank(id: "bog-v2-9", date: "2026-09-05")], ledger, reference)
    assert_equal [["bog-v2-1", "2026-09-03", "Groceries"]], gone.map { |g| [g["id"], g["date"], g.dig("moneywiz", "description")] }
    assert_empty M::CLI.unposted_gone([bank], ledger, reference)
  end

  def test_a_new_row_with_a_record_of_the_same_day_amount_and_category_goes_to_review
    stranger = "bog-v1-#{'d' * 64}-1"
    hidden = transaction(id: "hidden", memo: "[#{stranger}]")
    entry = plan([bank(id: "bog-v2-1")], [hidden]).first
    assert_equal %w[review hidden], [entry["status"], entry["candidates"].map { |t| t["gid"] }.join]
    assert_includes entry["reason"], "same day and amount"
    other_category = plan([bank(id: "bog-v2-1")], [hidden], categories: { "bog-v2-1" => "Cafe" }).first
    assert_equal "new", other_category["status"]
    same_category = plan([bank(id: "bog-v2-1")], [hidden], categories: { "bog-v2-1" => "Groceries" }).first
    assert_includes same_category["reason"], "day, amount and category"
    assert_equal "new", plan([bank(id: "bog-v2-1", date: "2026-09-03")], [hidden]).first["status"], "another day"
  end

  def test_a_copy_of_an_imported_record_is_a_candidate_although_it_carries_the_original_marker
    original = "bog-v1-#{'c' * 64}-1"
    copy = transaction(id: "copy", amount: -4339, date: "2026-11-27", memo: "[#{original}]")
    source = transaction(id: "source", amount: -6676, date: "2026-11-25", memo: "[#{original}]")
    row = bank(id: "bog-v2-1", amount: -4339, date: "2026-11-27")
    entry = plan([row], [copy, source], ledger: { original => { "status" => "imported", "gid" => "source" } }).first
    assert_equal %w[existing copy], entry.values_at("status", "match_gid")
    assert_equal "review", plan([row], [copy, source]).first["status"], "without the ledger only the lookalike check finds the copy"
    owned = plan([row], [copy], ledger: { original => { "status" => "imported", "gid" => "copy" } }).first
    assert_equal "review", owned["status"], "a record the ledger gives to that row is no match, only a lookalike"
    refute owned.key?("match_gid")
  end

  def test_an_operation_listed_again_under_a_new_id_matches_the_record_of_the_old_one
    old = "bog-v2-100"
    record = transaction(id: "app1", memo: "[#{old}]")
    ledger = { old => { "status" => "imported", "gid" => "app1", "unposted" => { "date" => "2026-09-01" } } }
    relisted = bank(id: "bog-v2-200", bank_status: "A")
    entry = plan([relisted], [record], ledger: ledger).first
    assert_equal %w[existing app1], entry.values_at("status", "match_gid")
    assert_includes entry["reason"], old
    reference = FakeReference.new([@account], [record], {})
    assert_empty M::CLI.unposted_gone([relisted], ledger, reference, [entry]), "a record taken over by the new row is not reported as gone"
    refute_empty M::CLI.unposted_gone([relisted], ledger, reference)
    still_listed = plan([bank(id: old, bank_status: "A"), relisted], [record], ledger: ledger)
    assert_equal [["existing", "app1"], ["new", nil]], still_listed.map { |e| e.values_at("status", "match_gid") }, "while the old ID is listed, its record stays its own"
    after_apply = ledger.merge("bog-v2-200" => { "status" => "matched", "gid" => "app1" })
    assert_empty M::CLI.unposted_gone([relisted], after_apply, reference)
    assert_equal "existing", plan([relisted], [record], ledger: after_apply).first["status"]
  end

  def with_fake_application(banks: [bank])
    Dir.mktmpdir do |dir|
      source = File.join(dir, "fake-app.sqlite")
      db = SQLite3::Database.new(source)
      db.execute("CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER, Z_NAME TEXT)")
      db.execute("INSERT INTO Z_PRIMARYKEY VALUES (11, 'BankChequeAccount'), (48, 'WithdrawTransaction')")
      db.execute("CREATE TABLE ZSYNCOBJECT (Z_PK INTEGER, Z_ENT INTEGER, ZGID TEXT, ZNAME TEXT, ZCURRENCYNAME TEXT, ZARCHIVED INTEGER, ZACCOUNT2 INTEGER, ZDATE1 REAL, ZAMOUNT1 REAL, ZDESC2 TEXT, ZNOTES1 TEXT)")
      db.execute("INSERT INTO ZSYNCOBJECT (Z_PK,Z_ENT,ZGID,ZNAME,ZCURRENCYNAME,ZARCHIVED) VALUES (1,11,'account-1','Solo ლ','GEL',0)")
      db.execute("CREATE TABLE ZCATEGORYASSIGMENT (ZTRANSACTION INTEGER,ZCATEGORY INTEGER)")
      fake_statement = File.join(dir, "input.xlsx")
      File.write(fake_statement, "test input")
      plan = { "config" => @config, "sources" => [{ "path" => fake_statement, "sha256" => Digest::SHA256.file(fake_statement).hexdigest }],
               "entries" => [bank(status: "new")], "decisions" => {} }
      calls = []
      snapshots = -> { M::Snapshot.take(source, directory: File.join(dir, "backups")) }
      save_in_fake_app = lambda do |url|
        calls << url
        params = URI.decode_www_form(URI(url).query).to_h
        db.execute("INSERT INTO ZSYNCOBJECT (Z_PK,Z_ENT,ZGID,ZACCOUNT2,ZDATE1,ZAMOUNT1,ZDESC2,ZNOTES1) VALUES (?,48,?,1,?,?,?,?)",
                   [calls.size + 1, "created-#{calls.size}", Time.local(*params.fetch("date").scan(/\d+/).map(&:to_i)).to_i - 978_307_200, params.fetch("amount").to_f * -1, params.fetch("description"), params["memo"].to_s])
      end
      M::CLI.stub(:load_bank, banks) do
        yield dir, plan, calls, snapshots, save_in_fake_app
      end
    ensure
      db&.close
    end
  end

  def test_apply_twice_creates_once_and_verifies_app_record
    with_fake_application do |dir, plan, calls, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      capture_io { runner.apply(plan); runner.apply(plan) }
      assert_equal 1, calls.size
      assert_equal "created-1", runner.ledger.dig("bank1", "gid")
    end
  end

  def test_apply_reuses_verification_snapshots_and_keeps_only_one_backup
    second = bank(id: "bank2", amount: -2000)
    with_fake_application(banks: [bank, second]) do |dir, plan, calls, snapshots, opener|
      taken = []
      counting = -> { snapshots.call.tap { |path| taken << path } }
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: counting, opener: opener)
      plan = plan.merge("entries" => [bank(status: "new"), second.merge("status" => "new")])
      capture_io { runner.apply(plan) }
      assert_equal 2, calls.size
      assert_equal %w[created-1 created-2], %w[bank1 bank2].map { |id| runner.ledger.dig(id, "gid") }
      # One retained backup plus one verification copy per entry; nothing copied twice.
      assert_equal 3, taken.size
      assert_equal [File.basename(taken.first)], Dir.children(File.join(dir, "backups"))
    end
  end

  def test_apply_with_decisions_file_creates_decided_new_rows_and_honors_defer
    second = bank(id: "bank2", amount: -2000)
    with_fake_application(banks: [bank, second]) do |dir, plan, calls, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      # The page showed bank1 on review and bank2 as New; the reviewer marked bank1 new and deferred bank2.
      plan = plan.merge("entries" => [bank(status: "review", reason: "ambiguous"), second.merge("status" => "new")])
      decisions = { "decisions" => { "bank1" => { "action" => "new" }, "bank2" => { "action" => "defer" } },
                    "category_overrides" => {}, "merchant_rules" => { "shop" => { "category" => "Groceries", "always" => false } } }
      capture_io { runner.apply(plan, decisions) }
      assert_equal 1, calls.size
      assert_includes calls.first, "memo=%5Bbank1%5D"
      assert_equal "created-1", runner.ledger.dig("bank1", "gid")
      assert_nil runner.ledger["bank2"], "deferred rows are neither created nor remembered"
      assert_equal false, runner.merchant_rules.dig("shop", "always")
    end
  end

  def test_apply_with_decisions_file_rejects_unknown_ids_and_skips_decided_rows
    with_fake_application do |dir, plan, calls, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      stray = { "decisions" => { "other" => { "action" => "skip" } }, "category_overrides" => {}, "merchant_rules" => {} }
      assert_raises(M::Error) { runner.apply(plan, stray) }
      skip = { "decisions" => { "bank1" => { "action" => "skip" } }, "category_overrides" => {}, "merchant_rules" => {} }
      capture_io { runner.apply(plan, skip) }
      assert_empty calls
      assert_equal "skipped", runner.ledger.dig("bank1", "status")
    end
  end

  def test_apply_persists_merchant_rules_including_declined_answers
    with_fake_application do |dir, plan, calls, snapshots, opener|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      runner.save({}, { "old" => { "category" => "Cafe", "always" => true }, "wolt" => { "category" => "Cafe", "always" => true } })
      plan = plan.merge("merchant_rules" => { "wolt" => { "category" => "Cafe", "always" => false }, "nikora" => { "category" => "Groceries", "always" => true } })
      capture_io { runner.apply(plan) }
      assert_equal 1, calls.size
      rules = runner.merchant_rules
      assert_equal true, rules.dig("old", "always"), "existing rules survive"
      assert_equal false, rules.dig("wolt", "always"), "plan answers replace older ones"
      assert_equal "Groceries", rules.dig("nikora", "category")
      assert_equal "created-1", runner.ledger.dig("bank1", "gid")
    end
  end

  def test_apply_refuses_when_the_app_is_not_running_and_release_clears_a_dead_reservation
    with_fake_application do |dir, plan, calls, snapshots, opener|
      config = @config.merge("app_process" => "NoSuchProcess#{Process.pid}", "verification_seconds" => 5)
      runner = M::Runner.new(config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      error = assert_raises(M::Error) { runner.apply(plan) }
      assert_includes error.message, "not running", "operational config keys do not invalidate the plan"
      assert_empty calls
      other = M::Runner.new(@config.merge("match_days" => 9), state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      assert_includes assert_raises(M::Error) { other.apply(plan) }.message, "match_days"
      # A reservation left by a lost URL is released only when the app is up and holds no marked record.
      runner.save({ "bank1" => { "status" => "dispatching", "at" => "2026-09-11T23:08:40Z" } }, {})
      assert_raises(M::Error) { runner.release("bank1") }
      running = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: opener)
      capture_io { running.release("bank1") }
      assert_nil running.ledger["bank1"]
      assert_raises(M::Error) { running.release("bank1") }
      capture_io { running.apply(plan) }
      assert_equal 1, calls.size
      assert_raises(M::Error, "imported rows are never released") { running.release("bank1") }
    end
  end

  def test_crash_after_app_save_is_reconciled_without_second_dispatch
    with_fake_application do |dir, plan, calls, snapshots, save_app|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: ->(url) { save_app.call(url); raise M::Error, "simulated process failure" })
      assert_raises(M::Error) { runner.apply(plan) }
      assert_equal "dispatching", runner.ledger.dig("bank1", "status")
      capture_io { runner.apply(plan) }
      assert_equal 1, calls.size
      assert_equal "created-1", runner.ledger.dig("bank1", "gid")
    end
  end

  def test_timeout_without_save_retains_reservation_and_stops_retries
    with_fake_application do |dir, plan, calls, snapshots, _|
      runner = M::Runner.new(@config, state_path: File.join(dir, "ledger.json"), snapshotter: snapshots, opener: ->(url) { calls << url })
      error = assert_raises(M::Error) { runner.apply(plan) }
      assert_includes error.message, "Save unconfirmed"
      assert_equal "dispatching", runner.ledger.dig("bank1", "status")
      assert_raises(M::Error) { runner.apply(plan) }
      assert_equal 1, calls.size
    end
  end
end
