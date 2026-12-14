# Read-only Play download for the isolated AV Android 15 QA device.
require 'digest'
require 'open3'

module PlayApks
  module_function

  PACKAGE = 'fstapp.AV25'
  TARGET = { sdk: 35, abi: 'arm64-v8a', density: 280, languages: %w[en cs] }.freeze
  DENSITIES = { 'ldpi' => 120, 'mdpi' => 160, 'tvdpi' => 213, 'hdpi' => 240,
                'xhdpi' => 320, 'xxhdpi' => 480, 'xxxhdpi' => 640 }.freeze

  def validate!(request, tenant, ref)
    valid = ref == 'refs/heads/main' && tenant == 'absolventskyvelehrad' &&
            request.size == 5 && request['operation'] == 'app.download-apks' &&
            request['packageName'] == PACKAGE && request['versionCode'].is_a?(Integer) &&
            request['versionCode'].between?(1, 2_100_000_000) &&
            %w[apkSigningCertificateSha256 apkArtifactPassphrase].all? do |key|
              request[key].is_a?(String) && request[key].match?(/\A[a-f0-9]{64}\z/)
            end
    raise 'Invalid protected AV APK download request' unless valid
  end

  def variant_id(group, ids)
    info = group.targeting_info
    raise 'Unexpected Play targeting package' if info&.package_name && info.package_name != PACKAGE
    variants = Array(info&.variant)
    return ids.first if ids.one? && variants.empty?

    matches = variants.filter_map do |variant|
      number = variant.variant_number || 0
      next unless ids.include?(number)
      target = variant.targeting
      next if target&.multi_abi_targeting || target&.texture_compression_format_targeting ||
              target&.screen_density_targeting
      next if target&.abi_targeting && !Array(target.abi_targeting.value).any? { |abi| abi.alias == 'ARM64_V8A' }
      sdk = target&.sdk_version_targeting
      if sdk
        minimums = Array(sdk.value).map(&:min)
        next unless minimums.one? && minimums.first.is_a?(Integer) && minimums.first <= TARGET[:sdk]
        next if Array(sdk.alternatives).any? { |alt| alt.min > minimums.first && alt.min <= TARGET[:sdk] }
      end
      number
    end
    raise 'No compatible Play split variant for AV QA device' if matches.empty?
    matches.max
  end

  # Android favors downscaling the higher-resolution resource at intermediate densities.
  def density_split(names)
    available = names.filter_map do |name|
      suffix = name.delete_prefix('config.')
      dpi = DENSITIES[suffix] || (suffix.to_i if suffix.match?(/\A[1-9]\d{1,3}dpi\z/))
      [dpi, name] if dpi && name.start_with?('config.')
    end.sort
    target = TARGET[:density]
    low = available.reverse.find { |dpi, _| dpi <= target }
    high = available.find { |dpi, _| dpi >= target }
    return (low || high)&.last unless low && high
    (2 * low.first - target) * high.first > target * target ? low.last : high.last
  end

  def selection(group)
    universal = group.generated_universal_apk
    return [nil, { '' => universal }] if universal

    variants = Array(group.generated_split_apks).select { |apk| apk.module_name == 'base' }
                                               .group_by { |apk| apk.variant_id || 0 }
    variant = variant_id(group, variants.keys)
    apks = variants.fetch(variant).group_by { |apk| apk.split_id.to_s }
    names = ['', 'config.arm64_v8a', density_split(apks.keys)].compact
    names.concat(TARGET[:languages].map { |lang| "config.#{lang}" } & apks.keys)
    raise 'Missing or duplicate required AV split' unless names.all? { |name| apks[name]&.one? }
    [variant, names.to_h { |name| [name, apks.fetch(name).first] }]
  end

  def tool(*args)
    output, _, status = Open3.capture3(*args)
    raise 'Android SDK verification failed' unless status.success?
    output
  end

  def verify!(tools, path, split, version, certificate)
    level = TARGET[:sdk].to_s
    signed = tool(File.join(tools, 'apksigner'), 'verify', '--print-certs',
                  '--min-sdk-version', level, '--max-sdk-version', level, path)
    hashes = signed.each_line.filter_map do |line|
      signer = line.strip.match(/\ASigner #\d+ certificate SHA-256 digest: ([0-9a-f]{64})\z/i)
      next signer[1].downcase if signer

      # APKs with a signing lineage report their signer by SDK range.
      rotation = line.strip.match(/\ASigner \(minSdkVersion=(\d+)( \(dev release=true\))?, maxSdkVersion=(\d+)\) certificate SHA-256 digest: ([0-9a-f]{64})\z/i)
      next unless rotation
      minimum = rotation[1].to_i + (rotation[2] ? 1 : 0)
      next unless TARGET[:sdk].between?(minimum, rotation[3].to_i)
      rotation[4].downcase
    end
    unless hashes == [certificate]
      found = hashes.empty? ? 'none reported' : hashes.join(', ')
      raise "Play APK signer mismatch for SDK #{level} (#{File.basename(path)}): #{found}"
    end

    manifest = tool(File.join(tools, 'aapt'), 'dump', 'badging', path)
    package = manifest.lines.find { |line| line.start_with?('package: ') }.to_s
    fields = package.scan(/(\w+)='([^']*)'/).to_h
    raise 'Play APK identity mismatch' unless fields['name'] == PACKAGE &&
      fields['versionCode'] == version.to_s && fields['split'].to_s == split
    minimum = manifest[/^sdkVersion:'(\d+)'/, 1]
    maximum = manifest[/^maxSdkVersion:'(\d+)'/, 1]
    raise 'Incompatible APK SDK' if (minimum && minimum.to_i > TARGET[:sdk]) || (maximum && maximum.to_i < TARGET[:sdk])
  end

  def download(service, request, directory)
    version = request.fetch('versionCode')
    certificate = request.fetch('apkSigningCertificateSha256')
    groups = Array(service.list_generatedapks(PACKAGE, version).generated_apks).select do |group|
      group.certificate_sha256_hash.to_s.downcase.delete(':') == certificate
    end
    raise 'Expected one Play signing group for the approved certificate' unless groups.one?
    variant, apks = selection(groups.first)
    ids = apks.values.map(&:download_id)
    raise 'Missing or duplicate Play download ID' unless ids.all? { |id| id.is_a?(String) && !id.empty? } && ids.uniq == ids

    tools = Dir.glob(File.join(ENV.fetch('ANDROID_HOME'), 'build-tools', '*'))
               .select { |dir| File.basename(dir).match?(/\A\d+\.\d+\.\d+\z/) }
               .max_by { |dir| File.basename(dir).split('.').map(&:to_i) }
    raise 'Android build tools unavailable' unless tools
    output = File.join(directory, 'play-apks')
    Dir.mkdir(output, 0o700)
    files = apks.map do |split, apk|
      name = split.empty? ? (variant.nil? ? 'universal' : 'base') : split
      path = File.join(output, "#{name}.apk")
      service.download_generatedapk(PACKAGE, version, apk.download_id, download_dest: path)
      verify!(tools, path, split, version, certificate)
      { file: "play-apks/#{name}.apk", splitId: split, sha256: Digest::SHA256.file(path).hexdigest, bytes: File.size(path) }
    end
    { versionCode: version, apkSigningCertificateSha256: certificate, target: TARGET, variantId: variant, apks: files }
  end
end
