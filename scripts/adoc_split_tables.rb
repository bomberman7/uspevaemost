#!/usr/bin/env ruby
# frozen_string_literal: true
#
# adoc_split_tables.rb — splits long description cells in AsciiDoc Release Notes
# tables so rows break neatly across PDF pages (asciidoctor-pdf).
#
# Problem: asciidoctor-pdf does NOT split a table row across pages.
#   * a row taller than the remaining page space moves entirely to the next
#     page, leaving a large gap at the bottom of the page;
#   * a row taller than a full page gets CLIPPED (content is lost).
#
# Solution: this script rewrites such rows into several shorter rows
# (continuation rows), so a long description flows across page boundaries.
# Split points are chosen at sentence/word boundaries only.
#
# Table format it looks for (Release Notes):
#   [width="100%", cols="^1a,6a"]
#   |===
#   | BANS-1234 | Description text ...
#   |===
# The first cell must match an issue-key regex (default: [A-Z][A-Z0-9_]*-\d+).
# Tables with another shape are left untouched (used only for pagination
# estimation).
#
# Usage:
#   ruby scripts/adoc_split_tables.rb input.adoc                  # result -> stdout
#   ruby scripts/adoc_split_tables.rb input.adoc -o out.adoc      # result -> file
#   ruby scripts/adoc_split_tables.rb input.adoc --in-place       # rewrite (creates .bak)
#   ruby scripts/adoc_split_tables.rb input.adoc --mode check     # report only
#
# Defaults follow the asciidoctor-pdf default theme:
#   A4 (595.28 x 841.89 pt), page margin 36 pt, cell font 10.5 pt
#   (inherited from base), line height 1.15, cell padding 2 pt,
#   table border 0.5 pt. Override with the options below if your theme differs.
#
# Options:
#   -o, --output FILE       write result to FILE
#       --in-place          rewrite the input file (keeps a .bak backup)
#   -m, --mode MODE         fill | cap | check (default: fill)
#                             fill  - simulate pagination; split rows at page
#                                      boundaries so pages are filled neatly
#                             cap   - only split rows taller than a full page
#                                      (prevents clipping, minimal changes)
#                             check - report problem rows, change nothing
#       --continuation WHAT empty | repeat (default: empty)
#                             what to put in the ID cell of continuation rows
#       --max-lines N       (cap mode) max lines per chunk instead of full page
#       --page NAME         a4 | letter | legal | WxH in pt (default: a4)
#       --margin PT         page margin in pt (default: 36)
#       --font-size PT      cell font size in pt (default: 10.5)
#       --line-height X     cell line height (default: 1.15)
#       --cell-padding PT   cell padding in pt (default: 2)
#       --safety X          safety factor on estimated heights (default: 1.12)
#       --id-regex RE       regex for the issue-key cell (default: [A-Z][A-Z0-9_]*-\d+)
#       --cols A,B          fallback column ratio when a table has no cols attr
#       --start-offset PT   space already used on the first page (title/TOC)
#       --json              machine-readable report to stdout
#   -q, --quiet             suppress the human-readable summary (stderr)

Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8

require 'optparse'
require 'json'

PAGE_SIZES = {
  'a4'     => [595.28, 841.89],
  'letter' => [612.0,  792.0],
  'legal'  => [612.0, 1008.0],
}.freeze

DEFAULTS = {
  page: 'a4',
  margin: 36.0,
  font_size: 10.5,
  line_height: 1.15,
  cell_padding: 2.0,
  border_width: 0.5,
  safety: 1.12,
  mode: 'fill',
  continuation: 'empty',
  min_chunk_lines: 2,
  default_cols: nil,
  start_offset: 0.0,
  block_gap: 12.0,
  id_regex: /\A[A-Z][A-Z0-9_]*-\d+\z/,
}.freeze

# ---------------------------------------------------------------- text metrics

# Rough per-character width in em for a serif face (Noto Serif / DejaVu).
# The global --safety factor absorbs the remaining error.
def char_em(ch)
  case ch
  when /\s/                           then 0.30
  when /[ijlft.,:;'"!|()\[\]{}\/\\-]/ then 0.38
  when /[wmWMШЩЖЫЮФДБ№@]/             then 0.72
  when /[A-ZА-ЯЁ0-9]/                 then 0.60
  else                                     0.52
  end
end

def text_width(text, font_size)
  w = 0.0
  text.each_char { |c| w += char_em(c) }
  w * font_size
end

# Greedy word wrap; returns the array of wrapped lines.
def wrap_lines(text, max_width, font_size)
  words = text.split(/\s+/).reject(&:empty?)
  lines = []
  cur = ''
  words.each do |w|
    cand = cur.empty? ? w : cur + ' ' + w
    if text_width(cand, font_size) <= max_width || cur.empty?
      cur = cand
    else
      lines << cur
      cur = w
    end
  end
  lines << cur unless cur.empty?
  lines
end

def line_count(text, max_width, font_size)
  wrap_lines(text, max_width, font_size).size
end

def line_height_pt(opts)
  opts[:font_size] * opts[:line_height] * opts[:safety]
end

# Height of a row whose description wraps into n lines.
def row_height(n_lines, opts)
  n_lines * line_height_pt(opts) + 2 * opts[:cell_padding] + opts[:border_width]
end

# Max whole lines that fit into the given vertical space.
def max_lines_for(height, opts)
  usable = height - 2 * opts[:cell_padding] - opts[:border_width]
  return 0 if usable <= 0
  (usable / line_height_pt(opts)).floor
end

# ------------------------------------------------------------------ geometry

def page_size(opts)
  if (m = opts[:page].to_s.match(/\A(\d+(?:\.\d+)?)\s*x\s*(\d+(?:\.\d+)?)\z/i))
    [m[1].to_f, m[2].to_f]
  else
    PAGE_SIZES.fetch(opts[:page].to_s.downcase, PAGE_SIZES['a4'])
  end
end

def content_width(opts)
  page_w, = page_size(opts)
  page_w - 2 * opts[:margin]
end

def content_height(opts)
  _, page_h = page_size(opts)
  page_h - 2 * opts[:margin]
end

# Text width available in the description column.
# cols_ratio: [id_multiplier, desc_multiplier]; table_frac: 0..1 of content width.
def desc_text_width(cols_ratio, table_frac, opts)
  total = cols_ratio.sum
  return content_width(opts) * table_frac if total <= 0
  col_w = content_width(opts) * table_frac * (cols_ratio[1] / total.to_f)
  col_w - 2 * opts[:cell_padding] - opts[:border_width]
end

# ---------------------------------------------------------------- adoc parsing

ATTR_LINE   = /\A\[[^\]]*\]\s*\z/
TABLE_DELIM = /\A\|={3,}\s*\z/
ROW_START   = /\A\|/
HEADING     = /\A(={1,6})\s+(.+?)\s*\z/
PAGE_BREAK  = /\A<{3,}\s*\z/
DOC_ATTR    = /\A:[^ :]+:/

# Split the document into :line and :table blocks.
# A :table block carries attribute line indices and the body between delimiters.
def segment(lines)
  blocks = []
  i = 0
  while i < lines.size
    if lines[i] =~ TABLE_DELIM
      j = i + 1
      j += 1 while j < lines.size && lines[j] !~ TABLE_DELIM
      close = j < lines.size ? j : nil # nil = unterminated until EOF
      a = i - 1
      a -= 1 while a >= 0 && lines[a] =~ ATTR_LINE
      blocks << {
        type: :table, attr_start: a + 1, open: i, close: close,
        body: lines[(i + 1)...(close || lines.size)]
      }
      i = (close || lines.size - 1) + 1
    else
      blocks << { type: :line, idx: i, line: lines[i] }
      i += 1
    end
  end
  blocks
end

# Parse a table body into rows: { cells: [...], raw: [...] }.
# Escaped pipes (\|) stay verbatim; only real separators split cells.
def parse_rows(body)
  rows = []
  body.each do |l|
    if l =~ ROW_START
      cells = l.sub(/\A\|/, '').split(/(?<!\\)\|/)
      rows << { cells: cells.map(&:strip), raw: [l] }
    elsif rows.last
      rows.last[:raw] << l
      rows.last[:cells].last << ' ' + l.strip if rows.last[:cells].last
    end
  end
  rows
end

# Only simple prose can be safely reflowed; skip lists/blocks/inline macros
# that would break when wrapped.
def simple_text?(cell)
  return false if cell.nil? || cell.strip.empty?
  return false if cell =~ /\A[*.\-+_|]/          # list/block/separator start
  return false if cell.include?('image:') || cell.include?('xref:')
  return false if cell.include?('http') && cell.include?('[')
  true
end

# Column ratio and table width fraction from the table attribute lines.
# cols="^1a,6a" -> [1, 6]; width="100%" -> 1.0. Returns [ratio_or_nil, frac].
def table_geometry(attr_lines, opts)
  attrs = attr_lines.join(' ')
  ratio = nil
  if (m = attrs.match(/cols\s*=\s*"([^"]+)"/)) || (m = attrs.match(/cols=(\S+)/))
    specs = m[1].split(',')
    mults = specs.map do |spec|
      s = spec.gsub(/[\^<>.]/, '')
      (cm = s.match(/\A(\d+)?[a-zA-Z]*\z/)) ? (cm[1] || '1').to_i : nil
    end
    # skip colspan tables (spec letter "s") and anything unparsable
    ratio = mults if mults.size >= 2 && mults.all? { |x| x.is_a?(Integer) } &&
                     specs.none? { |sp| sp =~ /s/ } && mults.sum.positive?
  end
  ratio ||= opts[:default_cols] if opts[:default_cols]
  frac = 1.0
  if (m = attrs.match(/width\s*=\s*"?(\d+(?:\.\d+)?)%"?/))
    frac = m[1].to_f / 100.0
  end
  [ratio, frac]
end

# Take words so the chunk wraps into at most target_lines lines.
# Prefers a sentence boundary near the end of the chunk. Returns [chunk, rest].
def take_lines(text, target_lines, max_width, font_size)
  return [text, nil] if target_lines <= 0
  words = text.split(/\s+/).reject(&:empty?)
  return [nil, text] if words.empty?

  taken = 0
  lines = 1
  cur = ''
  words.each_with_index do |w, idx|
    cand = cur.empty? ? w : cur + ' ' + w
    if text_width(cand, font_size) <= max_width || cur.empty?
      cur = cand
      taken = idx + 1
    else
      break if lines >= target_lines
      lines += 1
      cur = w
      taken = idx + 1
    end
  end

  # snap back to the last sentence end, if it keeps >= 60% of the chunk
  if taken < words.size
    best = nil
    (0...taken).each { |k| best = k if words[k] =~ /[.;:!?»]\z/ }
    if best && best + 1 >= (taken * 0.6).ceil && best + 1 < taken
      taken = best + 1
    end
  end

  chunk = words[0...taken].join(' ')
  rest = words[taken..]&.join(' ')
  rest = nil if rest && rest.empty?
  [chunk, rest]
end

# ----------------------------------------------------------------- pagination

# Tracks used vertical space on the current page.
class Cursor
  attr_reader :full, :pages
  attr_accessor :y

  def initialize(full_h, start_offset)
    @full = full_h
    @y = start_offset
    @pages = 1
  end

  def new_page!
    @pages += 1
    @y = 0
  end

  def remaining
    @full - @y
  end

  def fits?(h)
    @y + h <= @full
  end

  # unbreakable content: move to a new page when it does not fit
  def place!(h)
    new_page! unless fits?(h)
    @y += h
  end

  # breakable content: flows across pages
  def add!(h)
    while h > remaining
      h -= remaining
      new_page!
    end
    @y += h
  end
end

HEADING_SCALE = { 1 => 2.3, 2 => 1.3, 3 => 1.16, 4 => 1.06, 5 => 1.0, 6 => 1.0 }.freeze

def heading_height(level, opts)
  fs = opts[:font_size] * HEADING_SCALE.fetch(level, 1.0)
  fs * opts[:line_height] * opts[:safety] + 30.0 * opts[:safety] # + heading margins
end

# ---------------------------------------------------------------- transform

# Split text into chunks: first <= first_lines, then full-page chunks.
# Every emitted chunk is placed on the cursor. Returns the chunk list.
def split_into(text, first_lines, cursor, est_w, opts)
  out = []
  rest = text
  target = first_lines
  loop do
    c, rest = take_lines(rest, target, est_w, opts[:font_size])
    break if c.nil?
    out << c
    cursor.place!(row_height(line_count(c, est_w, opts[:font_size]), opts))
    break if rest.nil?
    target = max_lines_for(cursor.full, opts)
  end
  out
end

# If the final chunk is tiny and the previous full-page chunk has room, merge.
def merge_tiny_tail(chunks, est_w, opts)
  return chunks if chunks.size < 2
  full_cap = max_lines_for(content_height(opts), opts)
  last = chunks[-1]
  prev = chunks[-2]
  if line_count(last, est_w, opts[:font_size]) < opts[:min_chunk_lines] &&
     line_count(prev, est_w, opts[:font_size]) +
     line_count(last, est_w, opts[:font_size]) <= full_cap
    chunks[0..-3] + ["#{prev} #{last}"]
  else
    chunks
  end
end

# Does this table look like a Release-Notes table (issue key | description)?
def release_notes_table?(rows, ratio, opts, id_re)
  return false if ratio.nil?
  return false unless rows.size >= 1 && rows[0][:cells].size == 2
  return false unless rows[0][:cells][0] =~ id_re
  rows.all? { |r| r[:cells].size <= 2 }
end

# Rewrite one table. Returns [new_body_lines, report_entries].
def process_table(block, src_lines, cursor, opts, id_re, table_no)
  rows = parse_rows(block[:body])
  attr_lines = (block[:attr_start]...block[:open]).map { |k| src_lines[k] }
  ratio, frac = table_geometry(attr_lines, opts)
  rel = release_notes_table?(rows, ratio, opts, id_re)
  est_w = desc_text_width(ratio || [1, 6], frac, opts)
  full_cap = max_lines_for(content_height(opts), opts)

  details = []
  new_body = []
  rows.each_with_index do |row, ri|
    cells = row[:cells]
    desc = cells[1]

    transformable = rel && cells.size == 2 && cells[0] =~ id_re && simple_text?(desc)
    unless transformable
      # passthrough row: estimate height for pagination only
      n = [line_count(cells.join(' '), est_w, opts[:font_size]), 1].max
      cursor.place!(row_height(n, opts))
      new_body.concat(row[:raw])
      next
    end

    n_lines = line_count(desc, est_w, opts[:font_size])
    h = row_height(n_lines, opts)
    chunks = nil

    if opts[:mode] == 'cap'
      cap = opts[:max_lines] || full_cap
      if n_lines > cap
        chunks = []
        rest = desc
        loop do
          c, rest = take_lines(rest, cap, est_w, opts[:font_size])
          break if c.nil?
          chunks << c
          cursor.place!(row_height(line_count(c, est_w, opts[:font_size]), opts))
          break if rest.nil?
        end
      else
        cursor.place!(h)
      end
    else # fill
      if cursor.fits?(h)
        cursor.y += h
      else
        first_lines = max_lines_for(cursor.remaining, opts)
        if first_lines < opts[:min_chunk_lines]
          cursor.new_page!
          if cursor.fits?(h)
            cursor.y += h # fits a fresh page -> move the whole row
          else
            # taller than a full page: chunk across fresh pages
            chunks = split_into(desc, max_lines_for(cursor.full, opts),
                                cursor, est_w, opts)
          end
        else
          c1, rest = take_lines(desc, first_lines, est_w, opts[:font_size])
          if rest.nil?
            cursor.place!(h) # estimate conflict -> leave the row as is
          else
            # fill the rest of the current page, continue on the next one
            cursor.y += row_height(line_count(c1, est_w, opts[:font_size]), opts)
            cursor.new_page!
            chunks = [c1] +
                     split_into(rest, max_lines_for(cursor.full, opts),
                                cursor, est_w, opts)
          end
        end
      end
    end

    if chunks && !chunks.empty?
      chunks = merge_tiny_tail(chunks, est_w, opts)
      details << {
        table: table_no, row: ri + 1, id: cells[0],
        lines_before: n_lines,
        chunk_lines: chunks.map { |c| line_count(c, est_w, opts[:font_size]) }
      }
      chunks.each_with_index do |c, ci|
        left = (ci.zero? || opts[:continuation] == 'repeat') ? cells[0] : ''
        new_body << (left.empty? ? "| | #{c}" : "| #{left} | #{c}")
      end
    else
      new_body.concat(row[:raw])
    end
  end

  [new_body, details]
end

# ---------------------------------------------------------------- check mode

def check_table(block, src_lines, cursor, opts, id_re, report, table_no)
  rows = parse_rows(block[:body])
  attr_lines = (block[:attr_start]...block[:open]).map { |k| src_lines[k] }
  ratio, frac = table_geometry(attr_lines, opts)
  rel = release_notes_table?(rows, ratio, opts, id_re)
  est_w = desc_text_width(ratio || [1, 6], frac, opts)
  full_h = content_height(opts)

  rows.each_with_index do |row, ri|
    cells = row[:cells]
    n = [line_count(cells.join(' '), est_w, opts[:font_size]), 1].max
    h = row_height(n, opts)
    cursor.place!(h)
    next unless rel && cells.size == 2 && cells[0] =~ id_re && simple_text?(cells[1])

    report[:rows_scanned] += 1
    next unless h > full_h

    report[:clip_risk] << {
      table: table_no, row: ri + 1, id: cells[0],
      lines: n, height_pt: h.round(1), full_page_pt: full_h.round(1)
    }
  end
end

# ------------------------------------------------------------------- main

def build_arg_parser(opts)
  OptionParser.new do |p|
    p.banner = "Usage: ruby #{File.basename($PROGRAM_NAME)} input.adoc [options]"
    p.separator("\nOutput:")
    p.on('-o FILE', '--output FILE', 'write result to FILE') { |v| opts[:output] = v }
    p.on('--in-place', 'rewrite the input file (keeps a .bak backup)') { opts[:in_place] = true }
    p.separator("\nBehaviour:")
    p.on('-m MODE', '--mode MODE', %w[fill cap check], 'fill | cap | check (default: fill)') { |v| opts[:mode] = v }
    p.on('--continuation WHAT', %w[empty repeat], 'ID cell in continuation rows: empty | repeat') do |v|
      opts[:continuation] = v
    end
    p.on('--max-lines N', Integer, 'cap mode: max lines per chunk') { |v| opts[:max_lines] = v }
    p.on('--start-offset PT', Float, 'space already used on page 1 (pt)') { |v| opts[:start_offset] = v }
    p.separator("\nGeometry (asciidoctor-pdf default theme):")
    p.on('--page NAME', 'a4 | letter | legal | WxH (pt)') { |v| opts[:page] = v }
    p.on('--margin PT', Float, 'page margin in pt (default: 36)') { |v| opts[:margin] = v }
    p.on('--font-size PT', Float, 'cell font size in pt (default: 10.5)') { |v| opts[:font_size] = v }
    p.on('--line-height X', Float, 'cell line height (default: 1.15)') { |v| opts[:line_height] = v }
    p.on('--cell-padding PT', Float, 'cell padding in pt (default: 2)') { |v| opts[:cell_padding] = v }
    p.on('--safety X', Float, 'safety factor on heights (default: 1.12)') { |v| opts[:safety] = v }
    p.on('--cols A,B', 'fallback column ratio for tables without cols attr') do |v|
      opts[:default_cols] = v.split(',').map(&:to_i)
    end
    p.on('--id-regex RE', 'regex for the issue-key cell') { |v| opts[:id_regex] = Regexp.new(v).freeze }
    p.separator("\nReporting:")
    p.on('--json', 'machine-readable report to stdout') { opts[:json] = true }
    p.on('-q', '--quiet', 'suppress summary (stderr)') { opts[:quiet] = true }
  end
end

def print_summary(input, report, opts)
  warn "input      : #{input}"
  warn "mode       : #{opts[:mode]}"
  warn "tables     : #{report[:tables]}   rows scanned: #{report[:rows_scanned]}"
  if opts[:mode] == 'check'
    warn "clip risk  : #{report[:clip_risk].size} row(s) taller than a full page"
    report[:clip_risk].each do |r|
      warn format('  table %d row %d %s: ~%d lines (~%.0fpt > %.0fpt full page)',
                  r[:table], r[:row], r[:id], r[:lines], r[:height_pt], r[:full_page_pt])
    end
  else
    warn "rows split : #{report[:split_details].size}"
    report[:split_details].each do |d|
      warn format('  table %d row %d %s: %d lines -> chunks %s',
                  d[:table], d[:row], d[:id], d[:lines_before], d[:chunk_lines].inspect)
    end
  end
  warn "pages (est): #{report[:pages_est]}"
end

def main(argv)
  opts = DEFAULTS.dup
  opts[:id_regex] = DEFAULTS[:id_regex]
  build_arg_parser(opts).parse!(argv)

  input = argv.shift
  abort 'ERROR: input .adoc file is required' if input.nil?
  abort "ERROR: no such file: #{input}" unless File.file?(input)

  src = File.read(input)
  crlf = src.include?("\r\n")
  lines = src.split(/\r?\n/, -1)

  cursor = Cursor.new(content_height(opts), [opts[:start_offset] || 0.0, 0.0].max)
  report = { tables: 0, rows_scanned: 0, rows_split: 0,
             split_details: [], clip_risk: [], pages_est: 1 }

  out_lines = []
  table_no = 0
  segment(lines).each do |b|
    if b[:type] == :line
      line = b[:line]
      out_lines << line
      if line =~ PAGE_BREAK
        cursor.new_page!
      elsif (m = line.match(HEADING))
        cursor.place!(heading_height(m[1].size, opts))
      elsif !line.strip.empty? && line !~ ATTR_LINE && line !~ DOC_ATTR && line !~ %r{\A//}
        # paragraph: estimate wrapped height at full content width
        n = line_count(line.strip, content_width(opts), opts[:font_size])
        cursor.add!(row_height([n, 1].max, opts) + opts[:block_gap])
      end
      next
    end

    table_no += 1
    report[:tables] += 1
    if opts[:mode] == 'check'
      check_table(b, lines, cursor, opts, opts[:id_regex], report, table_no)
    else
      new_body, details = process_table(b, lines, cursor, opts, opts[:id_regex], table_no)
      report[:split_details].concat(details)
      report[:rows_scanned] += details.size
      # NOTE: attribute lines before |=== were already emitted as :line blocks.
      out_lines << lines[b[:open]]
      out_lines.concat(new_body)
      out_lines << lines[b[:close]] if b[:close]
      next
    end
    out_lines << lines[b[:open]]
    out_lines.concat(b[:body])
    out_lines << lines[b[:close]] if b[:close]
  end
  report[:rows_split] = report[:split_details].size
  report[:pages_est] = cursor.pages

  if opts[:json]
    puts JSON.pretty_generate(report)
  else
    result = out_lines.join(crlf ? "\r\n" : "\n")
    if opts[:mode] == 'check'
      warn 'check mode: no output written' unless opts[:quiet]
    elsif opts[:in_place]
      backup = input + '.bak'
      File.write(backup, src) unless File.exist?(backup)
      File.write(input, result)
      warn "wrote     : #{input} (backup: #{backup})" unless opts[:quiet]
    elsif opts[:output]
      File.write(opts[:output], result)
      warn "wrote     : #{opts[:output]}" unless opts[:quiet]
    else
      $stdout.write(result)
    end
    print_summary(input, report, opts) unless opts[:quiet]
  end
end

main(ARGV) if $PROGRAM_NAME == __FILE__
