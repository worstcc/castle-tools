#!/usr/bin/env ruby

require 'English'
require 'digest'
require 'git'
require 'json'
require 'optparse'
require 'parallel'
require 'pathname'
require 'securerandom'
require 'seven_zip_ruby'
require 'tmpdir'

usage = "usage: #{File.basename($PROGRAM_NAME)} [options] [source directory] [output directory]"
options = {}
OptionParser.new do |opts|
  opts.banner = usage
  opts.separator ''
  opts.separator 'generates an installable mod data directory from a \'source\' directory.'
  opts.separator ''
  opts.separator 'expected directories in the source directory:'
  opts.separator '- audio (music & sound files in common audio formats)'
  opts.separator '- fonts (castle font files)'
  opts.separator '- src (swf script directories generated with syncScripts.rb)'
  opts.separator '- swf (game/levels swf files)'
  opts.separator ''
  opts.separator 'it also runs substitutions in script files:'
  opts.separator '- "$MODINFO" -> "<mod name> <date/version>", where \'<mod name>\' is specifed by \'--modName\' option, and <date/version> is the current system time in dev mode or version specified in \'version.txt\' file in source directory in public mode. The line that contains "$MODINFO" needs to be preceded by comment: \'// BUILD: MOD INFO\'.'
  opts.separator '- "$RANDOM(VALUE)" -> random value, inclusive'
  opts.separator '- in public mode, remove code surrounded by \'// BUILD: BEGIN DEV ONLY\' & \'// BUILD: END DEV ONLY\' comments.'
  opts.separator ''
  opts.on('-a','--archive','compress archive using 7zip') { options[:archive] = true }
  opts.on('-l','--protect','when using --archive, password protect the archive') { options[:protect] = true }
  opts.on('-nNAME','--modName NAME',String,'mod name to use for archive/$MODINFO') { |str| options[:modName] = str }
  opts.on('-vNAME','--modVersion NAME',String,'version to use for archive/$MODINFO') { |str| options[:modVersion] = str }
  opts.on('-tTESTER','--tester','tester name to use for $MODTESTER') { |str| options[:modTester] = str }
  opts.on('-p','--public','omit code in dev blocks, use version number over date for mod info') { options[:public] = true }
  opts.on('-f','--force','make build if data directory/archive already exists') { options[:force] = true }
  opts.on('-s','--sync','only sync swfs') { options[:sync] = true }
end.parse!
OPTIONS = options
abort usage if ARGV.length != 2

SRCDIR = File.expand_path(ARGV[0])
abort "error: directory '#{SRCDIR}' not found" unless Dir.exist?(SRCDIR)
OUTDIR = File.expand_path(ARGV[1])
abort "error: directory '#{OUTDIR}' not found" unless Dir.exist?(OUTDIR)
CRYPTRB = File.join(__dir__,'crypt.rb')
abort 'error: crypt.rb not found in source directory' unless File.exist?(CRYPTRB)
BSPRB = File.join(__dir__,'bsp.rb')
abort 'error: bsp.rb not found in source directory' unless File.exist?(BSPRB)
SYNCSCRIPTSRB = File.join(__dir__,'syncScripts.rb')
abort 'error: syncScripts.rb not found in source directory' unless File.exist?(SYNCSCRIPTSRB)
CONVERTAUDIORB = File.join(__dir__,'convertAudio.rb')
abort 'error: convertAudio.rb not found in source directory' unless File.exist?(CONVERTAUDIORB)
XWMAENCODE = File.join(__dir__,'xWMAEncode.exe')
abort 'error: xWMAEncode.exe not found in script directory' unless File.exist?(XWMAENCODE)

GITCURRENTCOMMIT = begin
  Git.open(SRCDIR).log(nil).execute.size
rescue ArgumentError
  nil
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

abort 'error: ruffle is not installed' unless commandExists?('ruffle')
abort 'error: ffmpeg is not installed' unless commandExists?('ffmpeg')
abort 'error: wine is not installed' if RbConfig::CONFIG['host_os'] =~ /linux/ && (!commandExists?('wine') || !commandExists?('winepath'))

AUDIODIR = File.join(SRCDIR,'audio')
FONTSDIR = File.join(SRCDIR,'fonts')
SWFSRCDIR = File.join(SRCDIR,'src')
SWFDIR = File.join(SRCDIR,'swf')

# abort if no source directories found or only src directory exists
abort 'error: source directory does not contain the expected directories' if (!Dir.exist?(AUDIODIR) && !Dir.exist?(FONTSDIR) && !Dir.exist?(SWFSRCDIR) && !Dir.exist?(SWFDIR)) || (Dir.exist?(SWFSRCDIR) && !Dir.exist?(AUDIODIR) && !Dir.exist?(FONTSDIR) && !Dir.exist?(SWFDIR))

buildFile = File.join(SRCDIR,'build.json')
buildJson = nil
buildJson = JSON.parse(File.read(buildFile)) if File.exist?(buildFile)

# set SWFFILES & get hash of repository files for build differentiation & random seed
if Dir.exist?(SWFDIR)
  SWFFILES = Dir.glob(File.join(SWFDIR,'*.swf'))

  digest = Digest::SHA256.new
  hashGroups = [Dir.glob(File.join(SWFDIR,'*.swf')).sort]
  hashGroups << Dir.glob(File.join(AUDIODIR,'*.{mp3,flac,ogg,aac,m4a,wav,opus}')).sort if Dir.exist?(AUDIODIR)
  hashGroups << Dir.glob(File.join(FONTSDIR,'*.{fnt,dds}')).sort if Dir.exist?(FONTSDIR)
  hashGroups.each_with_index do |files,index|
    digest.update('|') if index.positive?
    files.each { |file| digest.update(File.binread(file)) }
  end

  FILEHASH = digest.hexdigest
  srand(FILEHASH.to_i)
end

unless OPTIONS[:sync]
  # get mod info
  if OPTIONS[:modName]
    MODINFONAME = OPTIONS[:modName]
  elsif buildJson && buildJson['name']
    MODINFONAME = buildJson['name'].to_s.strip
  else
    warn 'mod name not specified, using \'Mod\' as the name'
    MODINFONAME = 'Mod'.freeze
  end
  if OPTIONS[:public]
    if OPTIONS[:version]
      MODINFOVERSION = OPTIONS[:modVersion]
    elsif buildJson && buildJson['version']
      MODINFOVERSION = buildJson['version'].to_s.strip
    else
      MODINFOVERSION = '1.0'.freeze
      warn 'version not specified, using \'1.0\' as the version'
    end
    MODINFOSTRING = "#{MODINFONAME} #{MODINFOVERSION}".freeze
  else
    MODINFOVERSION = GITCURRENTCOMMIT ? "b#{GITCURRENTCOMMIT}_#{FILEHASH[0...8]}".freeze : FILEHASH[0...8].freeze
    buildNum,buildHash = MODINFOVERSION.split('_',2)
    MODINFOSTRING = buildHash ? "#{MODINFONAME} #{buildNum} (#{buildHash})".freeze : "#{MODINFONAME} (#{MODINFOVERSION})".freeze
  end

  puts "building \"#{MODINFOSTRING}\""

  # get vanilla bsp/dev only whitelists
  VANILLABSPS = (buildJson && buildJson['vanillaBsps']) || []
  DEVONLYFILES = (buildJson && buildJson['devOnlyFiles']) || []

  OUTPUTVERSION = "#{MODINFONAME}_#{MODINFOVERSION}".gsub(/\s+/,'')
  BUILDFILE = options[:archive] ? File.join(OUTDIR,"#{OUTPUTVERSION}.7z") : File.join(OUTDIR,OUTPUTVERSION.to_s)
  if OPTIONS[:force]
    FileUtils.rm_rf(BUILDFILE) if File.exist?(BUILDFILE)
  elsif File.exist?(BUILDFILE)
    abort "error: build already made (#{BUILDFILE})"
  end

  # create output directories
  if OPTIONS[:archive]
    ARCHIVEDIR = Dir.mktmpdir
    DATADIR = File.join(ARCHIVEDIR,OUTPUTVERSION.to_s,'data')
    at_exit { FileUtils.rm_rf(ARCHIVEDIR) }
  else
    DATADIR = File.join(OUTDIR,OUTPUTVERSION.to_s,'data')
    if OPTIONS[:force]
      FileUtils.rm_rf(DATADIR)
    elsif Dir.exist?(DATADIR)
      abort '\'data\' already exists in output directory'
    end
  end
  FileUtils.mkdir_p(DATADIR)

  # add changelog/readme files
  FileUtils.cp(File.join(SRCDIR,'buildChangelog.txt'),File.join(File.dirname(DATADIR),'changelog.txt')) if File.exist?(File.join(SRCDIR,'buildChangelog.txt'))
  FileUtils.cp(File.join(SRCDIR,'buildReadme.txt'),File.join(File.dirname(DATADIR),'readme.txt')) if File.exist?(File.join(SRCDIR,'buildReadme.txt'))
end

BLANKBSP = buildJson && buildJson['blankBsp'] == true
BLANKBSPNAME = (buildJson && buildJson['blankBspName']) || 'bspblank'

def processFonts!
  return unless Dir.exist?(FONTSDIR)

  puts 'copying fonts...'

  fontsDir = File.join(DATADIR,'fonts')
  FileUtils.mkdir(fontsDir)

  Dir.glob(File.join(FONTSDIR,'*')).each do |file|
    next unless File.file?(file)
    next if OPTIONS[:public] && DEVONLYFILES.include?(File.basename(file))

    FileUtils.cp(file,fontsDir)
  end
end

def findMetadataFromScript(startDir)
  current = startDir
  while current != SRCDIR && current != '/'
    return File.join(current,'metadata.json') if File.exist?(File.join(current,'metadata.json'))
    break if Dir.exist?(File.join(current,'scripts'))

    current = File.dirname(current)
  end
  nil
end

def truncatePath(path)
  path.sub("#{SRCDIR}/",'')
end

def scriptHash(dir)
  digest = Digest::SHA256.new
  Dir.glob(File.join(dir,'**','*.as')).sort.each { |file| digest.update(File.read(file)) }
  digest.hexdigest
end

def scriptStructure(dir)
  Dir.glob(File.join(dir,'**','*.as'))
     .map { |file| Pathname.new(file).relative_path_from(Pathname.new(dir)).to_s }
     .sort
     .join('\n')
end

def scriptsUnchanged?(swfFile,metadataFile)
  metadata = JSON.parse(File.read(metadataFile))
  return false unless metadata['swfHash'] == Digest::SHA256.file(swfFile).hexdigest

  scriptsDir = File.dirname(metadataFile)
  structureKnown = !metadata['scriptStructure'].nil?
  metadata['scriptHash'] == scriptHash(scriptsDir) &&
    (!structureKnown || metadata['scriptStructure'] == scriptStructure(scriptsDir))
rescue JSON::ParserError, Errno::ENOENT
  false
end

def mergeScriptStructure(originalMetadata,metadataFile)
  return originalMetadata unless originalMetadata

  synced = JSON.parse(File.read(metadataFile))
  structure = synced['scriptStructure']
  scriptHashes = synced['scriptHashes']
  return originalMetadata if structure.nil? && scriptHashes.nil?

  original = JSON.parse(originalMetadata)
  changed = false
  if structure && original['scriptStructure'] != structure
    original['scriptStructure'] = structure
    changed = true
  end
  if scriptHashes && original['scriptHashes'] != scriptHashes
    original['scriptHashes'] = scriptHashes
    changed = true
  end
  changed ? JSON.pretty_generate(original) : originalMetadata
rescue JSON::ParserError, Errno::ENOENT
  originalMetadata
end

def processBsps!
  return unless Dir.exist?(SWFSRCDIR)
  return unless Dir.exist?(SWFDIR)

  bspFiles = {}

  # collect bsp names
  Dir.glob(File.join(SWFSRCDIR,'**','*.as')).sort.each do |file|
    File.read(file).scan(/f_BSPLoadLevel\("\$?([\w-]+)"\)/) do |match|
      bspName = match[0]
      # "vanilla" bsps: starts with "bsp", id 1-61, optional letter a-d
      # exclude these by default to prevent unnecessary bsp building (edits of vanilla levels)
      next if bspName =~ /^bsp([1-9]|[1-5][0-9]|6[01])([a-d])?$/ && !VANILLABSPS.include?(bspName)

      # skip blank bsps
      next if bspName =~ /blank|nil/

      next if OPTIONS[:public] && DEVONLYFILES.include?(bspName)

      bspFiles[bspName] ||= file
    end
  end
  bspList = bspFiles.to_a
  return if bspList.empty? && !BLANKBSP

  puts 'creating bsps...'

  bspDir = File.join(DATADIR,'bsps')
  FileUtils.mkdir(bspDir)

  system(RbConfig.ruby,BSPRB,'-n',BLANKBSPNAME,'--blank',bspDir,out: File::NULL,err: File::NULL) if BLANKBSP

  # match bsp name to their swf file then create bsp
  Parallel.each(bspList,in_threads: Etc.nprocessors) do |(bspName,srcFile)|
    metadataFile = findMetadataFromScript(File.dirname(srcFile))
    unless metadataFile
      warn "(bsp) scripts directory not found for #{truncatePath(srcFile)}, skipping"
      next
    end

    metadata = JSON.parse(File.read(metadataFile))
    swfName = metadata['swfFilename']
    swfFile = File.join(SWFDIR,swfName)
    unless File.exist?(swfFile)
      warn "(bsp) swf file not found (#{truncatePath(swfFile)}), skipping"
      next
    end

    system(RbConfig.ruby,BSPRB,'-a','-n',bspName,swfFile,bspDir,out: File::NULL,err: File::NULL)
  end

  FileUtils.rm_r(bspDir) if Dir.empty?(bspDir)
end

def findMetadataForSwf(swfName)
  # cache metadata to avoid repeating parsing
  @metadataCache ||= begin
    cache = {}
    Dir.glob(File.join(SWFSRCDIR,'**','metadata.json')).each do |file|
      metadata = JSON.parse(File.read(file))
      cache[metadata['swfFilename']] = file
    end
    cache
  end
  @metadataCache[swfName]
end

def processSwfs!
  return unless SWFFILES

  unless OPTIONS[:sync]
    gameDir = File.join(DATADIR,'game')
    levelsDir = File.join(DATADIR,'levels')
    FileUtils.mkdir(gameDir)
    FileUtils.mkdir(levelsDir)
  end

  modifiedSwfs = {}

  SWFFILES.each do |swfFile|
    swfName = File.basename(swfFile)

    if OPTIONS[:public] && DEVONLYFILES.include?(swfName)
      tempSwf = "#{swfFile}.tmp"
      FileUtils.mv(swfFile,tempSwf)
      at_exit { FileUtils.mv(tempSwf,tempSwf.sub('.tmp','')) }
      next
    end

    # sync scripts
    metadataFile = findMetadataForSwf(swfName)
    next unless metadataFile

    scriptsDir = File.dirname(metadataFile)
    next unless Dir.exist?(scriptsDir)

    modifiedScripts = {}
    originalMetadata = nil
    devBlocks = 0
    modInfoCount = 0
    modTesterCount = 0
    randomCount = 0
    unless OPTIONS[:sync]
      # perform script substitutions
      Dir.glob(File.join(scriptsDir,'**','*.as')).each do |file|
        original = File.read(file)
        next unless original.include?('BUILD:')

        modified = original
        lineChanged = false

        # public mode: remove dev only blocks
        if OPTIONS[:public]
          modified = modified.gsub(%r{// BUILD: BEGIN DEV ONLY.*?// BUILD: END DEV ONLY}m,'')
          devBlocks += 1 if modified != original
        end

        # update '$MODINFO' & '$RANDOM()' in strings
        lines = modified.split("\n")
        lines.each_with_index do |line,i|
          nextLine = lines[i + 1]
          next unless nextLine

          if line.strip.include?('// BUILD: MOD INFO')
            if nextLine =~ /".*\$MODINFO.*"/
              lines[i + 1] = nextLine.gsub('$MODINFO',MODINFOSTRING)
              modInfoCount += 1
              lineChanged = true
            end
          elsif OPTIONS[:modTester] && line.strip.include?('// BUILD: MOD TESTER')
            if nextLine =~ /".*\$MODTESTER.*"/
              lines[i + 1] = nextLine.gsub('$MODTESTER',OPTIONS[:modTester])
              modTesterCount += 1
              lineChanged = true
            end
          elsif line.strip.include?('// BUILD: RANDOM')
            if nextLine =~ /"s*\$RANDOM\((\d+)\)\s*"/
              randomVal = Regexp.last_match(1).to_i
              if randomVal.positive?
                lines[i + 1] = nextLine.gsub(/"s*\$RANDOM\((\d+)\)\s*"/,rand(1..randomVal).to_s)
                randomCount += 1
                lineChanged = true
              else
                warn '(swf) not substituting non-positive random value'
              end
            end
          end
        end

        modified = lines.join("\n") if lineChanged

        next unless modified != original

        File.write(file,modified)
        modifiedScripts[file] = original
      end
    end

    unless modifiedScripts.empty?
      originalMetadata = File.read(metadataFile)
      modifiedSwfs[swfFile] = File.read(swfFile)
    end

    next if modifiedScripts.empty? && scriptsUnchanged?(swfFile,metadataFile)

    puts "syncing #{swfName}"

    if system(RbConfig.ruby,SYNCSCRIPTSRB,swfFile,scriptsDir,out: File::NULL,err: File::NULL)
      puts "(swf) removed #{devBlocks} dev code block(s) from #{swfName}" if devBlocks.positive?
      puts "(swf) substituted #{modInfoCount} mod info string(s) in #{swfName}" if modInfoCount.positive?
      puts "(swf) substituted #{modTesterCount} mod tester string(s) in #{swfName}" if modTesterCount.positive?
      puts "(swf) substituted #{randomCount} random value(s) in #{swfName}" if randomCount.positive?
    else
      warn "(swf) scripts in #{swfName} failed to import"
    end

    # restore modified scripts
    modifiedScripts.each do |file,original|
      File.write(file,original)
    end
    File.write(metadataFile,mergeScriptStructure(originalMetadata,metadataFile)) unless originalMetadata.nil?
  end

  exit 0 if OPTIONS[:sync]

  # batch encrypt
  puts 'encrypting swfs...'
  tempDir = Dir.mktmpdir
  at_exit { FileUtils.rm_rf(tempDir) }
  system(RbConfig.ruby,CRYPTRB,'-e',SWFDIR,tempDir)
  Dir.glob(File.join(tempDir,'*.pak')).each do |pakFile|
    pakName = File.basename(pakFile)
    outDir = pakName.include?('level') ? levelsDir : gameDir
    FileUtils.mv(pakFile,outDir)
  end

  # generate dependent artifacts (e.g. bsps) while synced swfs are still in place
  begin
    yield if block_given?
  ensure
    # restore modified swfs
    modifiedSwfs.each do |swfFile,originalContent|
      File.write(swfFile,originalContent)
    end
  end
end

def processAudio!
  return unless Dir.exist?(AUDIODIR)

  puts 'converting audio...'

  audioFiles = Dir.glob(File.join(AUDIODIR,'*.{mp3,flac,ogg,aac,m4a,wav,opus}'))
  return if audioFiles.empty?

  if OPTIONS[:public]
    audioFiles.each do |file|
      next unless DEVONLYFILES.include?(File.basename(file))

      tempFile = "#{file}.tmp"
      FileUtils.mv(file,tempFile)
      at_exit { FileUtils.mv(tempFile,tempFile.sub('.tmp','')) }
    end
    audioFiles.reject! { |file| DEVONLYFILES.include?(File.basename(file)) }
  end

  musicDir = File.join(DATADIR,'music')
  soundsDir = File.join(DATADIR,'sounds')
  FileUtils.mkdir(musicDir)
  FileUtils.mkdir(soundsDir)

  soundsPattern = '(?i)sound|sfx'
  soundFiles = audioFiles.select { |file| File.basename(file).match?(/sound|sfx/i) }
  musicFiles = audioFiles - soundFiles

  unless soundFiles.empty?
    system(RbConfig.ruby,CONVERTAUDIORB,'--include',soundsPattern,AUDIODIR,soundsDir)
  end
  unless musicFiles.empty?
    system(RbConfig.ruby,CONVERTAUDIORB,'--exclude',soundsPattern,AUDIODIR,musicDir)
  end
end

def archive!
  return unless OPTIONS[:archive]

  password = nil
  if OPTIONS[:protect]
    password = SecureRandom.base64
    puts "creating archive... (password: #{password})"
  else
    puts 'creating archive...'
  end

  Dir.chdir(ARCHIVEDIR) do
    File.open(BUILDFILE,'wb') do |file|
      SevenZipRuby::Writer.open(file,password: password) do |szr|
        szr.method = 'LZMA2'
        szr.level = 9
        szr.add_directory(OUTPUTVERSION)
      end
    end
  end
end

if OPTIONS[:sync]
  processSwfs!
else
  processFonts!
  processSwfs! { processBsps! }
  processAudio!
  archive!
  puts "done (#{BUILDFILE})"
end
