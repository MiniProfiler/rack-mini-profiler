# frozen_string_literal: true

require 'mini_racer'

describe Rack::MiniProfiler::Views do
  let(:context) do
    ctx = MiniRacer::Context.new
    ctx.eval(<<~JS)
      var MiniProfiler = {
        formatDuration: function(d) { return (d || 0).toFixed(1); },
        timestampToRelative: function() { return ""; },
        renderDate: function() { return ""; },
        renderIndent: function() { return ""; },
        renderExecuteType: function() { return ""; },
        showTotalSqlCount: function() { return false; },
        getClientTimings: function() { return []; },
        getSqlTimings: function() { return []; },
        formatParameters: function() { return ""; },
        shareUrl: function(id) { return "results?id=" + id; },
        moreUrl: function(name) { return name + "?pp=help"; },
        flamegraphUrl: function(id) { return "flamegraph?id=" + id; },
        options: { path: "/mini-profiler-resources/" }
      };
    JS
    vendor = File.read(File.expand_path('../../lib/html/vendor.js', __dir__))
    ctx.eval(vendor[0...vendor.index('if (typeof prettyPrint')])
    ctx
  end

  def render(template, data)
    context.eval("MiniProfiler.templates.#{template}(#{data.to_json})")
  end

  let(:markup) { '<img src=x onerror=alert(1)>' }

  it 'escapes the snapshot group name and custom fields' do
    html = render('snapshotsList', {
      data: { group_name: markup, list: [{ id: 'a', custom_fields: { markup => markup } }] },
      allCustomFieldsNames: [markup]
    })
    expect(html).not_to include('<img')
    expect(html).to include('Snapshots for &#60;img')
  end

  it 'escapes the snapshot group name when there are no snapshots' do
    html = render('snapshotsList', { data: { group_name: markup, list: [] }, allCustomFieldsNames: [] })
    expect(html).not_to include('<img')
  end

  it 'escapes page, machine, timing and custom timing names and custom fields' do
    page = {
      id: 'a', name: markup, machine_name: markup, duration_milliseconds: 1,
      custom_timing_names: [markup], custom_timing_stats: { markup => { count: 1, duration: 1 } },
      custom_fields: { markup => markup, 'zero' => 0 },
      root: { id: 'r', name: markup, depth: 0, custom_timings: { markup => [{}] }, custom_timing_stats: { markup => { duration: 1 } } }
    }
    html = render('profilerTemplate', page)
    expect(html).not_to include('<img')
    expect(html).to include('<td class="profiler-label">0</td>')
  end

  it 'shows names that look like entities as written' do
    html = render('snapshotsList', { data: { group_name: 'R&amp;D', list: [] }, allCustomFieldsNames: [] })
    expect(html).to include('R&#38;amp;D')
  end
end
