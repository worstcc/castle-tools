#!/usr/bin/env ruby
require 'optparse'
require 'pathname'
require 'set'
require 'tempfile'
require 'json'
require 'digest'

def readMetadata(dir)
  metaFile = File.join(dir,'metadata.json')
  return nil unless File.exist?(metaFile)

  JSON.parse(File.read(metaFile))
end

def writeMetadata(dir,swfFilename,swfHash,scriptHash,scriptStructure,scriptHashes)
  metaFile = File.join(dir,'metadata.json')
  File.write(metaFile,JSON.pretty_generate({
                                             swfFilename: swfFilename,
                                             swfHash: swfHash,
                                             scriptHash: scriptHash,
                                             scriptStructure: scriptStructure,
                                             scriptHashes: scriptHashes
                                           }))
end

def hashScripts(dir)
  dir = File.join(dir,'scripts') unless File.directory?(dir)
  return nil unless Dir.exist?(dir)

  files = Dir.glob("#{dir}/**/*.as").sort
  Digest::SHA256.hexdigest(files.map { |file| File.read(file) }.join)
end

def typeKey(path,root)
  rel = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s
  parts = rel.split(File::SEPARATOR)

  keyParts = []

  if parts.first.start_with?('frame_')
    # main timeline
    keyParts << 'main'
    keyParts << parts[1..-2].map { |p| p.gsub(/\d+/,'') } # ignore frame numbers
    keyParts << File.basename(path)
  elsif parts.first.start_with?('DefineSprite_')
    # sprite timeline
    keyParts << 'sprite'
    keyParts << parts.map { |p| p.gsub(/\d+/,'') }[0..-2] # strip IDs in path
    keyParts << File.basename(path)
  end
  keyParts.flatten.join('/')
end

def jaccard(a,b)
  return 0.0 if a.empty? || b.empty?

  (a & b).size.to_f / (a | b).size
end

def multiSetJaccard(fa,fb)
  return 0.0 if fa.empty? || fb.empty?

  keys = fa.keys | fb.keys

  inter = keys.sum { |k| [fa[k].to_i,fb[k].to_i].min }
  union = keys.sum { |k| [fa[k].to_i,fb[k].to_i].max }

  inter.to_f / union
end

def tokenBigrams(tokens)
  tokens.each_cons(2).map { |a,b| "#{a}_#{b}" }
end

def preProcessScript(file)
  content = File.read(file)
  noComments = content.gsub(%r{//.*?$}, '')
                      .gsub(%r{/\*.*?\*/}m, '')

  normalized = noComments
               .gsub(/\b0x[0-9A-Fa-f]+\b/) { |hex| hex.to_i(16).to_s } # hex to decimal
               .gsub(/\bfor\s*\(/,'loop(') # for loops
               .gsub(/\bwhile\s*\(/,'loop(') # while loops
               .gsub(/\bltemp\d+\b/,'tmp') # local/temp variable names
               .gsub(/\b_loc\d+\b/,'tmp')
               .gsub(/var\s+\w+\s*=\s*([^;]+);/,'\1;') # var declarations
               .gsub(/var\s+\w+[^;]*;/, '')

  { raw: content, clean: noComments, tokens: normalized.scan(/\b[a-zA-Z_]\w*|\d+\b/) }
end

# Precompute every value similarity() needs so candidate scoring does not
# rescan the same script for every comparison.
def prepareScript(file)
  data = preProcessScript(file)
  raw = data[:raw]
  clean = data[:clean]
  tokens = data[:tokens]

  {
    tokens: tokens,
    tokenTally: tokens.tally,
    clipEvent: clipEventTypeFrom(raw),
    blank: clean.strip.empty?,
    bigrams: tokenBigrams(tokens).to_set,
    signatures: functionSignaturesFrom(clean),
    anchors: anchorsFrom(raw),
    strings: stringLiteralsFrom(raw)
  }
end

def functionSignaturesFrom(clean)
  clean.scan(/function\s+([a-zA-Z_]\w*)\s*\(([^)]*)\)/)
       .map { |name,params| "#{name}(#{params.gsub(/\s+/,'')})" }
       .to_set
end

def stringLiteralsFrom(raw)
  raw.scan(/'(?:\\.|[^'])*'|'(?:\\.|[^'])*'/).to_set
end

def anchorsFrom(raw)
  raw.scan(/(?:_root|_parent|this)(?:\.[a-zA-Z_]\w*)+/).to_set
end

def clipEventTypeFrom(raw)
  raw[/onClipEvent\s*\(\s*(\w+)\s*\)/,1]
end

def structuralTokens(tokens)
  tokens.map do |token|
    if token =~ /^\d+$/
      'num'
    elsif %w[true false].include?(token)
      'bool'
    else
      token
    end
  end
end

def structuralScore(a,b)
  scoreA = structuralTokens(a)
  scoreB = structuralTokens(b)
  jaccard(scoreA.to_set,scoreB.to_set)
end

def similarity(pA,pB)
  # abort on script type mismatch
  return 0.0 if pA[:clipEvent] && pB[:clipEvent] && pA[:clipEvent] != pB[:clipEvent]

  # blank handling (directional)
  blankA = pA[:blank]
  blankB = pB[:blank]
  return 0.0 if blankA && !blankB
  return 0.2 if !blankA && blankB
  return 0.2 if blankA && blankB

  tokenScore = multiSetJaccard(pA[:tokenTally],pB[:tokenTally])
  bigramScore = jaccard(pA[:bigrams],pB[:bigrams])
  signatureScore = jaccard(pA[:signatures],pB[:signatures])

  anchorsA = pA[:anchors]
  anchorsB = pB[:anchors]
  anchorScore = anchorsA.empty? && anchorsB.empty? ? 0.0 : jaccard(anchorsA,anchorsB)

  stringsA = pA[:strings]
  stringsB = pB[:strings]
  stringScore = stringsA.empty? && stringsB.empty? ? 0.0 : jaccard(stringsA,stringsB)

  0.35 * tokenScore + 0.25 * bigramScore + 0.15 * signatureScore + 0.1 * anchorScore + 0.1 * stringScore
end

def structureFingerprint(scripts)
  Dir.glob("#{scripts}/**/*.as")
     .map { |f| Pathname.new(f).relative_path_from(Pathname.new(scripts)).to_s }
     .sort
     .join('\n')
end

def relPath(path, root)
  Pathname.new(path).relative_path_from(Pathname.new(root)).to_s
end

def sha256File(path)
  Digest::SHA256.file(path).hexdigest
end

def normalizedPath(path,root)
  relPath(path,root).split(File::SEPARATOR).map { |part| part.gsub(/\d+/,'') }.join(File::SEPARATOR)
end

def pathAffinity(source,target,sourceRoot,targetRoot)
  sourceRel = relPath(source,sourceRoot)
  targetRel = relPath(target,targetRoot)
  score = 0
  score += 4 if sourceRel == targetRel
  score += 2 if File.basename(source) == File.basename(target)
  score += 2 if normalizedPath(source,sourceRoot) == normalizedPath(target,targetRoot)
  score += 1 if typeKey(source,sourceRoot) == typeKey(target,targetRoot)
  score
end

def collectScripts(root)
  scripts = Hash.new { |h,k| h[k] = [] }
  Dir.glob("#{root}/**/*.as") do |f|
    scripts[typeKey(f,root)] << f
  end
  scripts
end

def sameFile?(a,b)
  Digest::SHA256.file(a).hexdigest == Digest::SHA256.file(b).hexdigest
end

def matchScripts(dir,tempDir,currentScripts,tempScripts,previousScriptHashes = nil)
  sources = currentScripts.values.flatten
  targets = tempScripts.values.flatten
  sourceByHash = Hash.new { |hash,key| hash[key] = [] }
  sources.each { |source| sourceByHash[sha256File(source)] << source }
  targetHashes = {}
  targets.each { |target| targetHashes[target] = sha256File(target) }

  previousByHash = Hash.new { |hash,key| hash[key] = [] }
  if previousScriptHashes.is_a?(Hash)
    previousScriptHashes.each do |relative,hashes|
      next unless hashes.is_a?(Hash)

      [hashes['swf'],hashes['source']].compact.uniq.each do |hash|
        previousByHash[hash] << relative
      end
    end
  end

  usedSources = Set.new
  matchedTargets = Set.new
  mappedCount = 0
  exactCount = 0
  pathCount = 0
  similarityCount = 0
  unmatchedTargets = []

  # reuse the previous script identity when the new SWF still contains the
  # same script content; this survives sprite/frame ID changes and source edits
  targets.sort.each do |target|
    candidates = previousByHash[targetHashes[target]]
                 .map { |relative| File.join(dir,relative) }
                 .select { |source| File.file?(source) && !usedSources.include?(source) }
    next if candidates.empty?

    source = candidates.max_by { |candidate| [pathAffinity(candidate,target,dir,tempDir),candidate] }
    FileUtils.cp(source,target)
    usedSources.add(source)
    matchedTargets.add(target)
    mappedCount += 1
  end

  # the new SWF already contains the old script text; if that text exists in
  # the source directory, the target is already correct
  targets.sort.each do |target|
    next if matchedTargets.include?(target)

    hash = targetHashes[target]
    next unless sourceByHash.key?(hash)

    matchedTargets.add(target)
    exactCount += 1

    candidates = sourceByHash[hash].reject { |source| usedSources.include?(source) }
    unless candidates.empty?
      source = candidates.max_by { |candidate| [pathAffinity(candidate,target,dir,tempDir),candidate] }
      usedSources.add(source)
    end
  end

  # target text does not exist in the source directory: same path likely means
  # an edited source script
  targets.sort.each do |target|
    next if matchedTargets.include?(target)

    targetRelative = relPath(target,tempDir)
    source = sources.find { |candidate| relPath(candidate,dir) == targetRelative && !usedSources.include?(candidate) }
    unless source
      unmatchedTargets << target
      next
    end

    FileUtils.cp(source,target)
    usedSources.add(source)
    matchedTargets.add(target)
    pathCount += 1
  end

  # remaining targets need similarity matching; only unused sources compete
  unusedSources = sources.reject { |source| usedSources.include?(source) }
  sourceGroups = unusedSources.group_by { |source| typeKey(source,dir) }
  targetGroups = unmatchedTargets.group_by { |target| typeKey(target,tempDir) }
  sourceData = {}
  unusedSources.each { |source| sourceData[source] = prepareScript(source) }
  targetData = {}
  unmatchedTargets.each { |target| targetData[target] = prepareScript(target) }

  targetGroups.each do |type,targetList|
    groupSources = sourceGroups[type]
    next unless groupSources && !groupSources.empty?

    pairs = []
    targetList.each do |target|
      targetFeatures = targetData[target]
      targetLength = targetFeatures[:tokens].length
      next if targetLength.zero?

      groupSources.each do |source|
        next if usedSources.include?(source)

        sourceLength = sourceData[source][:tokens].length
        next if sourceLength.zero?

        ratio = targetLength > sourceLength ? targetLength.to_f / sourceLength : sourceLength.to_f / targetLength
        next unless ratio < 3.0

        score = similarity(sourceData[source],targetFeatures)
        next unless score >= 0.5

        pairs << [score,pathAffinity(source,target,dir,tempDir),source,target]
      end
    end

    pairs.sort_by! { |score,affinity,source,target| [-score,-affinity,source,target] }
    pairs.each do |score,_affinity,source,target|
      next if usedSources.include?(source) || matchedTargets.include?(target)

      sourceRelative = relPath(source,dir)
      targetRelative = relPath(target,tempDir)
      puts "#{sourceRelative} -> #{targetRelative} (#{score})" unless sourceRelative == targetRelative

      FileUtils.cp(source,target)
      usedSources.add(source)
      matchedTargets.add(target)
      similarityCount += 1
    end
  end

  scriptHashes = {}
  targets.each do |target|
    relative = relPath(target,tempDir)
    scriptHashes[relative] = {
      'swf' => targetHashes[target],
      'source' => sha256File(target)
    }
  end

  unmatchedCount = targets.count { |target| !matchedTargets.include?(target) }
  unusedCount = sources.count { |source| !usedSources.include?(source) }
  puts "scripts: #{targets.size} target(s), #{sources.size} source(s); #{mappedCount} mapped, #{exactCount} exact, #{pathCount} path, #{similarityCount} similarity, #{unmatchedCount} unmatched target(s), #{unusedCount} unused source(s)"
  {
    mapped: mappedCount,
    exact: exactCount,
    path: pathCount,
    similarity: similarityCount,
    unmatched: unmatchedCount,
    unused: unusedCount,
    scriptHashes: scriptHashes
  }
end

def currentScriptHashes(dir,previousScriptHashes = nil)
  result = {}
  Dir.glob(File.join(dir,'**','*.as')).each do |file|
    relative = relPath(file,dir)
    sourceHash = sha256File(file)
    previous = previousScriptHashes.is_a?(Hash) ? previousScriptHashes[relative] : nil
    swfHash = previous.is_a?(Hash) && previous['swf'] ? previous['swf'] : sourceHash
    result[relative] = {
      'swf' => swfHash,
      'source' => sourceHash
    }
  end
  result
end

usage = "usage: #{File.basename($PROGRAM_NAME)} [options] [swf] [scripts directory]"
options = {}
OptionParser.new do |opts|
  opts.banner = usage
  opts.on('-f','--forceSync','force syncing if swf is different/scripts are unchanged (use when swf is renamed)') { options[:forceSync] = true }
end.parse!
abort usage if ARGV.length != 2

swf = File.expand_path(ARGV[0])
abort "error: input '#{File.basename(swf)}' not found" unless File.exist?(swf)
dir = File.expand_path(ARGV[1])

# check if directory is a ffdec script export directory (avoid wiping directories)
if Dir.exist?(dir)
  dirEntries = Dir.glob('*',base: dir).to_set
  exportFiles = Set.new(['scripts','metadata.json'])
  abort 'error: directory is not a valid script export directory (contains more than \'scripts\' and \'metadata.json\')' unless dirEntries.subset?(exportFiles)
end

swfFilename = File.basename(swf)
swfHash = Digest::SHA256.file(swf).hexdigest

currentMetadata = readMetadata(dir)
structureMatches = false
unless options[:forceSync]
  if currentMetadata
    abort "error: swf file mismatch (expected '#{currentMetadata['swfFilename']}')" unless currentMetadata['swfFilename'] == swfFilename
    scriptHash = hashScripts(dir)
    scriptStructure = structureFingerprint(dir)
    structureKnown = !currentMetadata['scriptStructure'].nil?
    if currentMetadata['swfHash'] == swfHash &&
       currentMetadata['scriptHash'] == scriptHash &&
       (!structureKnown || currentMetadata['scriptStructure'] == scriptStructure)
      if !structureKnown || currentMetadata['scriptHashes'].nil?
        writeMetadata(dir,swfFilename,swfHash,scriptHash,scriptStructure,currentScriptHashes(dir,currentMetadata['scriptHashes']))
      end
      warn 'swf & scripts are unchanged, skipping sync'
      exit 0
    end
    structureMatches = currentMetadata['swfHash'] == swfHash &&
                       structureKnown &&
                       currentMetadata['scriptStructure'] == scriptStructure
  end
end

def commandExists?(cmd)
  path = if RbConfig::CONFIG['host_os'] =~ /mswin|mingw|cygwin/
           `where.exe #{cmd}`.split("\n").first
         else
           `which #{cmd}`.strip
         end
  path.empty? ? false : path
end

ffdec = nil
if RUBY_PLATFORM =~ /mswin|mingw|jruby/
  ffdec = 'C:\\Program Files (x86)\\FFDec\\ffdec-cli.exe'
elsif RUBY_PLATFORM =~ /linux/
  ffdec = commandExists?('ffdec')
end
abort 'error: jpexs is not installed' if ffdec.nil? || !File.exist?(ffdec)

# initial export
system(ffdec,'-swfProfile','castle_crashers','-timeout','9999','-exportTimeout','9999','-export','script',dir.to_s,swf.to_s,out: File::NULL,err: File::NULL) unless Dir.exist?(dir)

# sync
scriptHashes = nil
if structureMatches
  # script structure matches the last synced swf, so import current scripts directly
  scriptHashes = currentScriptHashes(dir,currentMetadata && currentMetadata['scriptHashes'])
else
  tempDir = Dir.mktmpdir
  system(ffdec,'-swfProfile','castle_crashers','-timeout','9999','-exportTimeout','9999','-export','script',tempDir.to_s,swf.to_s,out: File::NULL,err: File::NULL)

  currentScripts = collectScripts(File.join(dir,'scripts'))
  tempScripts = collectScripts(File.join(tempDir,'scripts'))
  matchResult = matchScripts(dir,tempDir,currentScripts,tempScripts,currentMetadata && currentMetadata['scriptHashes'])
  scriptHashes = matchResult[:scriptHashes]

  FileUtils.rm_rf(dir)
  FileUtils.mv(tempDir,dir)
end

abort 'error: scripts failed to import due to syntax error(s)' unless system(ffdec,'-swfProfile','castle_crashers','-importScript',swf.to_s,swf.to_s,File.join(dir,'scripts'))

newSwfHash = Digest::SHA256.file(swf).hexdigest
scriptHash = hashScripts(dir)
writeMetadata(dir,swfFilename,newSwfHash,scriptHash,structureFingerprint(dir),scriptHashes || currentScriptHashes(dir,currentMetadata && currentMetadata['scriptHashes']))
