// Blob, File, Bun.file(), Bun.write() and FileSink.
//
// Every blob is one of the engine's, so cloning and posting it to a worker work
// without help. A file is an engine blob without bytes whose native type holds
// its description; the prototype methods below read that and never show it.
globalThis.__home_tool_blob_factory = function(host) {
  'use strict';
  const { fs, Buffer, process, nativeBytes, urlPath } = host;
  const NativeBlob = globalThis.Blob;
  const NativeFile = globalThis.File;
  const { apply, defineProperty, getOwnPropertyDescriptor, setPrototypeOf } = Reflect;
  const proto = NativeBlob.prototype;
  const nativeType = getOwnPropertyDescriptor(proto, 'type').get;
  const nativeSize = getOwnPropertyDescriptor(proto, 'size').get;
  const nativeSlice = proto.slice;
  const nativeName = getOwnPropertyDescriptor(NativeFile.prototype, 'name').get;
  const nativeModified = getOwnPropertyDescriptor(NativeFile.prototype, 'lastModified').get;
  const MARK = 'home-file/';
  const NEVER = 2 ** 52 - 1;
  // Types by file name extension, as Bun knows them: a prefix, then what follows it.
  const MIME_TYPES = `application/
vnd.lotus-1-2-3 123|vnd.1000minds.decision-model+xml 1km|x-7z-compressed 7z|x-authorware-bin aab u32 vox x32|x-authorware-map aam|x-authorware-seg aas|x-abiword abw|vnd.nokia.n-gage.ac+xml ac|vnd.americandynamics.acc acc|x-ace-compressed ace|vnd.acucobol acu|vnd.acucorp acutc atc|vnd.audiograph aep|x-font-type1 afm pfa pfb pfm|vnd.ibm.modcap afp list3820 listafp|vnd.age age|vnd.ahead.space ahead|postscript ai eps ps|vnd.adobe.air-application-installer-package+zip air|vnd.dvb.ait ait|vnd.amiga.ami ami|vnd.android.package-archive apk|x-ms-application application|vnd.lotus-approach apr|x-freearc arc|x-arj arj|pgp-signature asc sig|vnd.accpac.simply.aso aso|atom+xml atom|atomcat+xml atomcat|atomdeleted+xml atomdeleted|atomsvc+xml atomsvc|vnd.antix.game-component atx|applixware aw|vnd.airzip.filesecure.azf azf|vnd.airzip.filesecure.azs azs|vnd.amazon.ebook azw|x-msdownload bat com dll exe msi|x-bcpio bcpio|x-font-bdf bdf|vnd.syncml.dm+wbxml bdm|x-bdoc bdoc|vnd.realvnc.bed bed|vnd.fujitsu.oasysprs bh2|x-blorb blb blorb|vnd.bmi bmi|vnd.balsamiq.bmml+xml bmml|vnd.framemaker book fm frame maker|vnd.previewsystems.box box|x-bzip2 boz bz2|x-bzip bz|vnd.cluetrust.cartomobile-config c11amc|vnd.cluetrust.cartomobile-config-pkg c11amz|vnd.clonk.c4group c4d c4f c4g c4p c4u|vnd.ms-cab-compressed cab|vnd.tcpdump.pcap cap dmp pcap|vnd.curl.car car|vnd.ms-pki.seccat cat|x-cbr cb7 cba cbr cbt cbz|x-cocoa cco|x-director cct cst cxt dcr dir dxr fgd swa w3d|ccxml+xml ccxml|vnd.contact.cmsg cdbcmsg|x-netcdf cdf nc|cdfx+xml cdfx|vnd.mediastation.cdkey cdkey|cdmi-capability cdmia|cdmi-container cdmic|cdmi-domain cdmid|cdmi-object cdmio|cdmi-queue cdmiq|vnd.chemdraw+xml cdxml|vnd.cinderella cdy|pkix-cert cer|x-cfs-compressed cfs|x-chat chat|vnd.ms-htmlhelp chm|vnd.kde.kchart chrt|vnd.anser-web-certificate-issue-initiation cii|vnd.ms-artgalry cil|vnd.claymore cla|java-vm class|vnd.crick.clicker.keyboard clkk|vnd.crick.clicker.palette clkp|vnd.crick.clicker.template clkt|vnd.crick.clicker.wordbank clkw|vnd.crick.clicker clkx|x-msclip clp|vnd.cosmocaller cmc|vnd.yellowriver-custom-menu cmp|vnd.rim.cod cod|x-cpio cpio|cpl+xml cpl|mac-compactpro cpt|x-mscardfile crd|pkix-crl crl|x-x509-ca-cert crt der pem|x-chrome-extension crx|vnd.rig.cryptonote cryptonote|x-csh csh|vnd.citationstyles.style+xml csl|vnd.commonspace csp|cu-seeme cu|prs.cww cww|vnd.mobius.daf daf|vnd.dart dart|vnd.fdsn.seed dataless seed|davmount+xml davmount|vnd.dbf dbf|docbook+xml dbk|vnd.oma.dd2+xml dd2|vnd.fujixerox.ddd ddd|vnd.syncml.dmddf+xml ddf|x-debian-package deb udeb|vnd.dreamfactory dfac|x-dgc-compressed dgc|vnd.mobius.dis dis|x-apple-diskimage dmg|vnd.dna dna|msword doc dot|vnd.ms-word.document.macroenabled.12 docm|vnd.openxmlformats-officedocument.wordprocessingml.document docx|vnd.ms-word.template.macroenabled.12 dotm|vnd.openxmlformats-officedocument.wordprocessingml.template dotx|vnd.osgi.dp dp|vnd.dpgraph dpg|dssc+der dssc|x-dtbook+xml dtb|xml-dtd dtd|x-dvi dvi|atsc-dwd+xml dwd|vnd.spotfire.dxp dxp|java-archive ear jar war|ecmascript ecma es|vnd.novadigm.edm edm|vnd.novadigm.edx edx|vnd.picsel efif|vnd.pg.osasli ei6|emma+xml emma|emotionml+xml emotionml|x-msmetafile emz wmz|vnd.ms-fontobject eot|epub+zip epub|vnd.eszigno3+xml es3 et3|vnd.osgi.subsystem esa|vnd.epson.esf esf|x-eva eva|x-envoy evy|exi exi|express exp|vnd.novadigm.ext ext|andrew-inset ez|vnd.ezpix-album ez2|vnd.ezpix-package ez3|vnd.adobe.formscentral.fcdt fcdt|vnd.isac.fcs fcs|vnd.fdf fdf|fdt+xml fdt|vnd.denovo.fcselayout-link fe_launch|vnd.fujitsu.oasysgp fg5|x-xfig fig|vnd.micrografx.flo flo|vnd.kde.kivio flw|vnd.frogans.fnc fnc|vnd.software602.filler.form+xml fo|vnd.fsc.weblaunch fsc|vnd.fluxtime.clip ftc|vnd.anser-web-funds-transfer-initiation fti|vnd.adobe.fxp fxp fxpl|vnd.fuzzysheet fzs|vnd.geoplan g2w|vnd.geospace g3w|vnd.groove-account gac|x-tads gam|rpki-ghostbusters gbr|x-gca-compressed gca|vnd.google-apps.document gdoc|vnd.dynageo geo|geo+json geojson|vnd.geometry-explorer gex gre|vnd.geogebra.file ggb|vnd.geogebra.tool ggt|vnd.groove-help ghf|vnd.groove-identity-message gim|gml+xml gml|vnd.gmx gmx|x-gnumeric gnumeric|vnd.flographit gph|gpx+xml gpx|vnd.grafeq gqf gqs|srgs gram|x-gramps-xml gramps|vnd.groove-injector grv|srgs+xml grxml|x-font-ghostscript gsf|vnd.google-apps.spreadsheet gsheet|vnd.google-apps.presentation gslides|x-gtar gtar|vnd.groove-tool-message gtm|gxf gxf|vnd.geonext gxt|gzip gz|vnd.hal+xml hal|vnd.hbci hbci|x-virtualbox-hdd hdd|x-hdf hdf|atsc-held+xml held|hjson hjson|winhlp hlp|vnd.hp-hpgl hpgl|vnd.hp-hpid hpid|vnd.hp-hps hps|mac-binhex40 hqx|vnd.kenameaapp htke|vnd.yamaha.hv-dic hvd|vnd.yamaha.hv-voice hvp|vnd.yamaha.hv-script hvs|vnd.intergeo i2g|vnd.iccprofile icc icm|vnd.shana.informed.formdata ifm|vnd.igloader igl|vnd.insors.igm igm|vnd.micrografx.igx igx|vnd.shana.informed.interchange iif|vnd.accpac.simply.imp imp|vnd.ms-ims ims|inkml+xml ink inkml|x-install-instructions install|vnd.astraea-software.iota iota|ipfix ipfix|vnd.shana.informed.package ipk|vnd.ibm.rights-management irm|vnd.irepository.package+xml irp|x-iso9660-image iso|vnd.shana.informed.formtemplate itp|its+xml its|vnd.immervision-ivp ivp|vnd.immervision-ivu ivu|vnd.jam jam|x-java-archive-diff jardiff|vnd.jisp jisp|vnd.hp-jlyt jlt|x-java-jnlp-file jnlp|vnd.joost.joda-archive joda|json;charset=utf-8 json map|json5 json5|ld+json jsonld|jsonml+json jsonml|vnd.kde.karbon karbon|x-keepass2 kdbx|x-iwork-keynote-sffkey key|vnd.kde.kformula kfo|vnd.kidspiration kia|vnd.google-earth.kml+xml kml|vnd.google-earth.kmz kmz|vnd.kinar kne knp|vnd.kde.kontour kon|vnd.kde.kpresenter kpr kpt|vnd.ds-keypoint kpxx|vnd.kde.kspread ksp|vnd.kahootz ktr ktz|vnd.kde.kword kwd kwt|vnd.las.las+xml lasxml|x-latex latex|vnd.llamagraphics.life-balance.desktop lbd|vnd.llamagraphics.life-balance.exchange+xml lbe|vnd.hhe.lesson-player les|lgr+xml lgr|x-lzh-compressed lha lzh|vnd.route66.link66+xml link66|x-ms-shortcut lnk|lost+xml lostxml|vnd.ms-lrm lrm|vnd.frogans.ltf ltf|x-lua-bytecode luac|vnd.lotus-wordpro lwp|x-msmediaview m13 m14 mvb|mp21 m21 mp21|vnd.apple.mpegurl m3u8|mp4 m4p mp4s|mathematica ma mb nb|mads+xml mads|mmt-aei+xml maei|vnd.ecowin.chart mag|mathml+xml mathml|vnd.mobius.mbk mbk|mbox mbox|vnd.medcalcdata mc1|vnd.mcd mcd|x-msaccess mdb|metalink4+xml meta4|metalink+xml metalink|mets+xml mets|vnd.mfmp mfm|rpki-manifest mft|vnd.osgeo.mapguide.package mgp|vnd.proteus.magazine mgz|x-mie mie|vnd.mif mif|vnd.dolby.mlp mlp|vnd.chipnuts.karaoke-mmd mmd|vnd.smaf mmf|x-msmoney mny|x-mobipocket-ebook mobi|mods+xml mods|vnd.mophun.certificate mpc|dash+xml mpd|media-policy-dataset+xml mpf|vnd.apple.installer+xml mpkg|vnd.blueice.multipass mpm|vnd.mophun.application mpn|vnd.ms-project mpp mpt|vnd.ibm.minipay mpy|vnd.mobius.mqy mqy|marc mrc|marcxml+xml mrcx|mediaservercontrol+xml mscml|vnd.fdsn.mseed mseed|vnd.mseq mseq|vnd.epson.msf msf|vnd.ms-outlook msg|vnd.mobius.msl msl|vnd.muvee.style msty|vnd.musician mus|mmt-usd+xml musd|vnd.recordare.musicxml+xml musicxml|vnd.mapbox-vector-tile mvt|vnd.mfer mwf|mxf mxf|vnd.recordare.musicxml mxl|xv+xml mxml xhvml xvm xvml|vnd.triscape.mxs mxs|vnd.nokia.n-gage.symbian.install n-g|vnd.wolfram.player nbp|x-dtbncx+xml ncx|vnd.nokia.n-gage.data ngdat|vnd.nitf nitf ntf|vnd.neurolanguage.nlu nlu|vnd.enliven nml|vnd.noblenet-directory nnd|vnd.noblenet-sealer nns|vnd.noblenet-web nnw|n-quads nq|x-conference nsc|vnd.lotus-notes nsf|n-triples nt|x-iwork-numbers-sffnumbers numbers|x-nzb nzb|vnd.fujitsu.oasys2 oa2|vnd.fujitsu.oasys3 oa3|vnd.fujitsu.oasys oas|x-msbinder obd|vnd.openblox.game+xml obgx|oda oda|vnd.oasis.opendocument.database odb|vnd.oasis.opendocument.chart odc|vnd.oasis.opendocument.formula odf|vnd.oasis.opendocument.formula-template odft|vnd.oasis.opendocument.graphics odg|vnd.oasis.opendocument.image odi|vnd.oasis.opendocument.text-master odm|vnd.oasis.opendocument.presentation odp|vnd.oasis.opendocument.spreadsheet ods|vnd.oasis.opendocument.text odt|ogg ogx|omdoc+xml omdoc|onenote onepkg onetmp onetoc onetoc2|oebps-package+xml opf|vnd.palm oprc pqa|vnd.yamaha.openscoreformat osf|vnd.yamaha.openscoreformat.osfpvg+xml osfpvg|vnd.openstreetmap.data+xml osm|vnd.oasis.opendocument.chart-template otc|vnd.oasis.opendocument.graphics-template otg|vnd.oasis.opendocument.text-web oth|vnd.oasis.opendocument.image-template oti|vnd.oasis.opendocument.presentation-template otp|vnd.oasis.opendocument.spreadsheet-template ots|vnd.oasis.opendocument.text-template ott|x-virtualbox-ova ova|x-virtualbox-ovf ovf|rdf+xml owl rdf|oxps oxps|vnd.openofficeorg.extension oxt|pkcs10 p10|x-pkcs12 p12 pfx|x-pkcs7-certificates p7b spc|pkcs7-mime p7c p7m|x-pkcs7-certreqresp p7r|pkcs7-signature p7s|pkcs8 p8|x-ns-proxy-autoconfig pac|x-iwork-pages-sffpages pages|vnd.pawaafile paw|vnd.powerbuilder6 pbd|x-font-pcf pcf|vnd.hp-pcl pcl|vnd.hp-pclxl pclxl|vnd.curl.pcurl pcurl|x-pilot pdb|pdf pdf|font-tdpfr pfr|x-chess-pgn pgn|pgp-encrypted pgp|x-httpd-php php|pkixcmp pki|pkix-pkipath pkipath|vnd.apple.pkpass pkpass|x-perl pl pm|vnd.3gpp.pic-bw-large plb|vnd.mobius.plc plc|vnd.pocketlearn plf|pls+xml pls|vnd.ctc-posml pml|vnd.macports.portpkg portpkg|vnd.ms-powerpoint pot pps ppt|vnd.ms-powerpoint.template.macroenabled.12 potm|vnd.openxmlformats-officedocument.presentationml.template potx|vnd.ms-powerpoint.addin.macroenabled.12 ppam|vnd.cups-ppd ppd|vnd.ms-powerpoint.slideshow.macroenabled.12 ppsm|vnd.openxmlformats-officedocument.presentationml.slideshow ppsx|vnd.ms-powerpoint.presentation.macroenabled.12 pptm|vnd.openxmlformats-officedocument.presentationml.presentation pptx|vnd.lotus-freelance pre|pics-rules prf|provenance+xml provx|vnd.3gpp.pic-bw-small psb|x-font-linux-psf psf|pskc+xml pskcxml|vnd.pvi.ptid1 ptid|x-mspublisher pub|vnd.3gpp.pic-bw-var pvb|vnd.3m.post-it-notes pwn|vnd.epson.quickanime qam|vnd.intu.qbo qbo|vnd.intu.qfx qfx|vnd.publishare-delta-tree qps|vnd.quark.quarkxpress qwd qwt qxb qxd qxl qxt|raml+yaml raml|route-apd+xml rapd|x-rar-compressed rar|vnd.ipunplugged.rcprofile rcprofile|vnd.data-vision.rdz rdz|p2p-overlay+xml relo|vnd.businessobjects rep|x-dtbresource+xml res|reginfo+xml rif|x-research-info-systems ris|resource-lists+xml rl|resource-lists-diff+xml rld|vnd.rn-realmedia rm|vnd.jcp.javame.midlet-rms rms|vnd.rn-realmedia-vbr rmvb|relax-ng-compact-syntax rnc|xml rng xml xsd|rpki-roa roa|vnd.cloanto.rp9 rp9|x-redhat-package-manager rpm|vnd.nokia.radio-presets rpss|vnd.nokia.radio-preset rpst|sparql-query rq|rls-services+xml rs|atsc-rsat+xml rsat|rsd+xml rsd|urc-ressheet+xml rsheet|rss+xml rss|x-makeself run|route-usd+xml rusd|vnd.yamaha.smaf-audio saf|sbml+xml sbml|vnd.ibm.secure-container sc|x-msschedule scd|vnd.lotus-screencam scm|scvp-cv-request scq|scvp-cv-response scs|vnd.stardivision.draw sda|vnd.stardivision.calc sdc|vnd.stardivision.impress sdd|vnd.solent.sdkm+xml sdkd sdkm|sdp sdp|vnd.stardivision.writer sdw vor|x-sea sea|vnd.seemail see|vnd.sema sema|vnd.semd semd|vnd.semf semf|senml+xml senmlx|sensml+xml sensmlx|java-serialized-object ser|set-payment-initiation setpay|set-registration-initiation setreg|vnd.hydrostatix.sof-data sfd-h|vnd.spotfire.sfs sfs|vnd.stardivision.writer-global sgl|x-sh sh|x-shar shar|shf+xml shf|sieve sieve siv|vnd.symbian.install sis sisx|x-stuffit sit|x-stuffitx sitx|vnd.koan skd skm skp skt|vnd.ms-powerpoint.slide.macroenabled.12 sldm|vnd.openxmlformats-officedocument.presentationml.slide sldx|route-s-tsid+xml sls|vnd.epson.salt slt|vnd.stepmania.stepchart sm|vnd.stardivision.math smf|smil+xml smi smil|vnd.stepmania.package smzip|x-font-snf snf|vnd.yamaha.smaf-phrase spf|x-futuresplash spl|scvp-vp-response spp|scvp-vp-request spq|x-sql sql|x-wais-source src|x-subrip srt|sru+xml sru|sparql-results+xml srx|ssdl+xml ssdl|vnd.kodak-descriptor sse|vnd.epson.ssf ssf|ssml+xml ssml|vnd.sailingtracker.track st|vnd.sun.xml.calc.template stc|vnd.sun.xml.draw.template std|vnd.wt.stf stf|vnd.sun.xml.impress.template sti|hyperstudio stk|vnd.pg.format str|vnd.sun.xml.writer.template stw|vnd.sus-calendar sus susp|x-sv4cpio sv4cpio|x-sv4crc sv4crc|vnd.dvb.service svc|vnd.svd svd|x-shockwave-flash swf|vnd.aristanetworks.swi swi|swid+xml swidtag|vnd.sun.xml.calc sxc|vnd.sun.xml.draw sxd|vnd.sun.xml.writer.global sxg|vnd.sun.xml.impress sxi|vnd.sun.xml.math sxm|vnd.sun.xml.writer sxw|x-t3vm-image t3|vnd.mynfc taglet|vnd.tao.intent-module-archive tao|x-tar tar|vnd.3gpp2.tcap tcap|x-tcl tcl tk|urc-targetdesc+xml td|vnd.smart.teacher teacher|tei+xml tei teicorpus|x-tex tex|x-texinfo texi texinfo|thraud+xml tfi|x-tex-tfm tfm|vnd.ms-officetheme thmx|vnd.tmobile-livetv tmo|toml toml|x-bittorrent torrent|vnd.groove-tool-template tpl|vnd.trid.tpt tpt|vnd.trueapp tra|trig trig|x-msterminal trm|timestamped-data tsd|ttml+xml ttml|vnd.simtech-mindmapper twd twds|vnd.genomatix.tuxedo txd|vnd.mobius.txf txf|ubjson ubj|vnd.ufdl ufd ufdl|x-glulx ulx|vnd.umajin umj|vnd.unity unityweb|vnd.uoml+xml uoml|x-ustar ustar|vnd.uiq.theme utz|vnd.dece.data uvd uvf uvvd uvvf|vnd.dece.ttml+xml uvt uvvt|vnd.dece.unspecified uvvx uvx|vnd.dece.zip uvvz uvz|x-virtualbox-vbox vbox|x-virtualbox-vbox-extpack vbox-e|x-cdlink vcd|vnd.groove-vcard vcg|vnd.vcx vcx|x-virtualbox-vdi vdi|x-virtualbox-vhd vhd|vnd.visionary vis|x-virtualbox-vmdk vmdk|vnd.visio vsd vss vst vsw|vnd.vsf vsf|voicexml+xml vxml|x-doom wad|vnd.sun.wadl+xml wadl|wasm wasm|vnd.criticaltools.wbs+xml wbs|vnd.wap.wbxml wbxml|vnd.ms-works wcm wdb wks wps|x-web-app-manifest+json webapp|manifest+json webmanifest|vnd.pmi.widget wg|widget wgt|watcherinfo+xml wif|x-ms-wmd wmd|vnd.wap.wmlc wmlc|vnd.wap.wmlscriptc wmlsc|vnd.wordperfect wpd|vnd.ms-wpl wpl|vnd.wqd wqd|x-mswrite wri|wsdl+xml wsdl|wspolicy+xml wspolicy|vnd.webturbo wtb|xaml+xml xaml|x-silverlight-app xap|vnd.xara xar|xcap-att+xml xav|x-ms-xbap xbap|vnd.fujixerox.docuworks.binder xbd|xcap-caps+xml xca|calendar+xml xcs|xcap-diff+xml xdf|vnd.syncml.dm+xml xdm|vnd.adobe.xdp+xml xdp|dssc+xml xdssc|vnd.fujixerox.docuworks xdw|xcap-el+xml xel|xenc+xml xenc|patch-ops-error+xml xer|vnd.adobe.xfdf xfdf|vnd.xfdl xfdl|xhtml+xml xht xhtml|vnd.ms-excel xla xlc xlm xls xlt xlw|vnd.ms-excel.addin.macroenabled.12 xlam|xliff+xml xlf|vnd.ms-excel.sheet.binary.macroenabled.12 xlsb|vnd.ms-excel.sheet.macroenabled.12 xlsm|vnd.openxmlformats-officedocument.spreadsheetml.sheet xlsx|vnd.ms-excel.template.macroenabled.12 xltm|vnd.openxmlformats-officedocument.spreadsheetml.template xltx|xcap-ns+xml xns|vnd.olpc-sugar xo|xop+xml xop|x-xpinstall xpi|xproc+xml xpl|vnd.is-xpr xpr|vnd.ms-xpsdocument xps|vnd.intercon.formnet xpw xpx|xslt+xml xsl xslt|vnd.syncml+xml xsm|xspf+xml xspf|vnd.mozilla.xul+xml xul|x-xz xz|yang yang|yin+xml yin|x-zmachine z1 z2 z3 z4 z5 z6 z7 z8|vnd.zzazz.deck+xml zaz|zip zip|vnd.zul zir zirz|vnd.handheld-entertainment+xml zmm
audio/
x-aac aac|adpcm adp|x-aiff aif aifc aiff|amr amr|basic au snd|x-caf caf|vnd.dra dra|vnd.dts dts|vnd.dts.hd dtshd|vnd.nuera.ecelp4800 ecelp4800|vnd.nuera.ecelp7470 ecelp7470|vnd.nuera.ecelp9600 ecelp9600|vnd.digital-winds eol|x-flac flac|midi kar mid midi rmi|vnd.lucent.voice lvp|mpeg m2a m3a mp2 mp2a mp3 mpga|x-mpegurl m3u|x-m4a m4a|x-matroska mka|mp4 mp4a|mobile-xmf mxmf|ogg oga ogg opus spx|vnd.ms-playready.media.pya pya|x-realaudio ra|x-pn-realaudio ram|vnd.rip rip|x-pn-realaudio-plugin rmp|s3m s3m|silk sil|vnd.dece.audio uva uvva|x-wav wav|x-ms-wax wax|webm weba|x-ms-wma wma|xm xm
chemical/
x-cdx cdx|x-cif cif|x-cmdf cmdf|x-cml cml|x-csml csml|x-xyz xyz
font/
otf otf|collection ttc|ttf ttf|woff woff|woff2 woff2
image/
x-3ds 3ds|apng apng|avci avci|avcs avcs|avif avif|vnd.airzip.accelerator.azv azv|vnd.pco.b16 b16|x-ms-bmp bmp|prs.btif btif|cgm cgm|x-cmx cmx|vnd.ms-dds dds|vnd.djvu djv djvu|dicom-rle drle|vnd.dwg dwg|vnd.dxf dxf|emf emf|aces exr|vnd.fastbidsheet fbs|x-freehand fh fh4 fh5 fh7 fhc|fits fits|vnd.fpx fpx|vnd.fst fst|g3fax g3|gif gif|heic heic|heic-sequence heics|heif heif|heif-sequence heifs|hej2k hej2|hsj2 hsj2|x-icon ico|ief ief|jphc jhc|jls jls|x-jng jng|jp2 jp2 jpg2|jpeg jpe jpeg jpg|jpx jpf jpx|jph jph|jxr jxr|jxra jxra|jxrs jxrs|jxs jxs|jxsc jxsc|jxsi jxsi|jxss jxss|ktx ktx|ktx2 ktx2|vnd.ms-modi mdi|vnd.fujixerox.edmics-mmr mmr|vnd.net-fpx npx|x-portable-bitmap pbm|x-pict pct pic|x-pcx pcx|x-portable-graymap pgm|png png|x-portable-anymap pnm|x-portable-pixmap ppm|vnd.adobe.photoshop psd|prs.pti pti|x-cmu-raster ras|x-rgb rgb|vnd.fujixerox.edmics-rlc rlc|sgi sgi|x-mrsid-image sid|svg+xml svg svgz|t38 t38|vnd.tencent.tap tap|tiff-fx tfx|x-tga tga|tiff tif tiff|vnd.dece.graphic uvg uvi uvvg uvvi|vnd.valve.source.texture vtf|vnd.wap.wbmp wbmp|vnd.ms-photo wdp|webp webp|wmf wmf|x-xbitmap xbm|vnd.xiff xif|x-xpixmap xpm|x-xwindowdump xwd
message/
disposition-notification disposition-n|rfc822 eml mime|global-delivery-status u8dsn|global-headers u8hdr|global-disposition-notification u8mdn|global u8msg|vnd.wfa.wsc wsc
model/
3mf 3mf|vnd.valve.source.compiled-map bsp|vnd.collada+xml dae|vnd.dwf dwf|vnd.gdl gdl|gltf-binary glb|gltf+json gltf|vnd.gtw gtw|iges iges igs|mesh mesh msh silo|mtl mtl|obj obj|vnd.opengex ogex|prc prc|stl stl|step+xml stpx|step-xml+zip stpxz|step+zip stpz|u3d u3d|vnd.usdz+zip usdz|vnd.sap.vds vds|vrml vrml wrl|vnd.vtu vtu|x3d+xml x3d x3dz|x3d+fastinfoset x3db|x3d+binary x3dbz|x3d+vrml x3dv x3dvz|vnd.parasolid.transmit.binary x_b|vnd.parasolid.transmit.text x_t
text/
vnd.in3d.3dml 3dml|cache-manifest appcache manifest|x-asm asm s|x-c c cc cpp cxx dic h hh|javascript;charset=utf-8 cjs cts js jsx mjs mts mtsx ts tsx|coffeescript coffee litcoffee|plain;charset=utf-8 conf def in ini list log text txt|css;charset=utf-8 css|csv csv|vnd.curl curl|vnd.curl.dcurl dcurl|prs.lines.tag dsc|x-setext etx|x-fortran f f77 f90 for|vnd.fmi.flexstor flx|vnd.fly fly|vnd.familysearch.gedcom ged|vnd.graphviz gv|x-handlebars-template hbs|x-component htc|html;charset=utf-8 htm html shtml|calendar ics ifb|vnd.sun.j2me.app-descriptor jad|jade jade|x-java-source java|less less|x-lua lua|troff man me ms roff t tr|markdown markdown md|vnd.curl.mcurl mcurl|mdx mdx|x-markdown mkd|mathml mml|n3 n3|x-nfo nfo|x-opml opml|x-org org|x-pascal p pas|x-processing pde|rtf rtf|richtext rtx|x-sass sass|x-scss scss|vnd.curl.scurl scurl|x-sfv sfv|sgml sgm sgml|shex shex|slim slim slm|spdx spdx|vnd.in3d.spot spot|stylus styl stylus|vnd.dvb.subtitle sub|tab-separated-values tsv|turtle ttl|uri-list uri uris urls|x-uuencode uu|vcard vcard|x-vcard vcf|x-vcalendar vcs|vtt vtt|vnd.wap.wml wml|vnd.wap.wmlscript wmls|yaml yaml yml|x-suse-ymp ymp
video/
3gpp2 3g2|3gpp 3gp 3gpp|x-ms-asf asf asx|x-msvideo avi|vnd.dvb.file dvb|x-f4v f4v|x-fli fli|x-flv flv|vnd.fvt fvt|h261 h261|h263 h263|h264 h264|jpm jpgm jpm|jpeg jpgv|mpeg m1v m2v mpe mpeg mpg|iso.segment m4s|vnd.mpegurl m4u mxu|x-m4v m4v|mj2 mj2 mjp2|x-matroska mk3d mks mkv|x-mng mng|quicktime mov qt|x-sgi-movie movie|mp4 mp4 mp4v mpg4|ogg ogv|vnd.ms-playready.media.pyv pyv|x-smv smv|vnd.dece.hd uvh uvvh|vnd.dece.mobile uvm uvvm|vnd.dece.pd uvp uvvp|vnd.dece.sd uvs uvvs|vnd.uvvu.mp4 uvu uvvu|vnd.dece.video uvv uvvv|vnd.vivo viv|x-ms-vob vob|webm webm|x-ms-wm wm|x-ms-wmv wmv|x-ms-wmx wmx|x-ms-wvx wvx
x-conference/
x-cooltalk ice`;
  const files = new WeakMap();
  const names = new WeakMap();
  let pipeStream;
  /** Reads from a path and writes to a descriptor without copying through text, where the host can. */
  let readPath, writeFd;

  function coded(Type, code, message) {
    const error = new Type(message);
    error.code = code;
    return error;
  }
  const invalidType = message => coded(TypeError, 'ERR_INVALID_ARG_TYPE', message);
  const sleep = ms => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
  const isView = ArrayBuffer.isView;
  function isBuffer(value) {
    return value instanceof ArrayBuffer || value instanceof SharedArrayBuffer || host.types.isAnyArrayBuffer(value);
  }
  /** The bytes of a buffer or view, not copied; undefined for anything else. */
  function viewOf(value) {
    if (value === null || typeof value !== 'object') return undefined;
    if (isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
    return isBuffer(value) ? new Uint8Array(value) : undefined;
  }

  // ---- Types ----

  const COMPLETE = {
    'application/webassembly': 'application/wasm',
    'application/javascript': 'text/javascript;charset=utf-8',
    'application/json': 'application/json;charset=utf-8',
    'application/x-www-form-urlencoded': 'application/x-www-form-urlencoded;charset=UTF-8',
    'text/css': 'text/css;charset=utf-8',
    'text/html': 'text/html;charset=utf-8',
    'text/javascript': 'text/javascript;charset=utf-8',
    'text/jsx': 'text/javascript;charset=utf-8',
    'text/plain': 'text/plain;charset=utf-8',
  };
  function normalType(type) {
    if (typeof type !== 'string' || !/^[\x20-\x7e]*$/.test(type)) return '';
    if (Object.hasOwn(COMPLETE, type)) return COMPLETE[type];
    const lower = type.toLowerCase();
    return lower.startsWith(MARK) ? '' : lower;
  }
  let extensions;
  function typeForPath(path) {
    if (!extensions) {
      extensions = new Map();
      const lines = MIME_TYPES.split('\n');
      for (let i = 0; i < lines.length; i += 2) {
        for (const entry of lines[i + 1].split('|')) {
          const [type, ...names] = entry.split(' ');
          for (const name of names) extensions.set(name, lines[i] + type);
        }
      }
    }
    const name = path.slice(path.lastIndexOf('/') + 1);
    const dot = name.lastIndexOf('.');
    return (dot > 0 && extensions.get(name.slice(dot + 1).toLowerCase())) || 'application/octet-stream';
  }

  // ---- Files ----

  function encode(file) {
    return MARK + Buffer.from(JSON.stringify(file)).toString('hex');
  }
  /** What a file blob refers to, or undefined for bytes. Throws for anything that is not a blob. */
  function fileOf(blob) {
    const known = files.get(blob);
    if (known) return known;
    const type = apply(nativeType, blob, []);
    if (!type.startsWith(MARK)) return undefined;
    const file = JSON.parse(Buffer.from(type.slice(MARK.length), 'hex').toString());
    files.set(blob, file);
    return file;
  }
  function isBlob(value) {
    if (value === null || typeof value !== 'object') return false;
    try {
      apply(nativeType, value, []);
      return true;
    } catch {
      return false;
    }
  }
  /** `{path}` or `{fd}`, with `start` and `end` for a slice; undefined unless `value` is a file blob. */
  function fileRef(value) {
    return isBlob(value) ? fileOf(value) : undefined;
  }
  function fileBlob(file) {
    const blob = new NativeBlob([], { type: encode(file) });
    files.set(blob, file);
    return blob;
  }
  function checkPath(path) {
    if (path.includes('\0')) {
      throw coded(TypeError, 'ERR_INVALID_ARG_VALUE', `The argument 'path' must be a string, Uint8Array, or URL without null bytes. Received ${JSON.stringify(path)}`);
    }
    return path;
  }
  function checkFd(fd) {
    const problem = !Number.isInteger(fd) ? 'an integer' : fd < 0 || fd > 0x7fffffff ? '>= 0 && <= 2147483647' : undefined;
    if (problem) throw coded(RangeError, 'ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be ${problem}. Received ${fd}`);
    return fd;
  }
  /** `{path}` or `{fd}` for a path, URL, bytes of a path or descriptor; undefined for anything else. */
  function locate(value) {
    if (typeof value === 'string') return { path: checkPath(value) };
    if (typeof value === 'number') return { fd: checkFd(value) };
    if (value instanceof String) return { path: checkPath(String(value)) };
    if (value === null || typeof value !== 'object') return undefined;
    if (value instanceof URL || (typeof value.href === 'string' && typeof value.protocol === 'string' && typeof value.pathname === 'string')) {
      if (value.protocol !== 'file:') throw coded(TypeError, 'ERR_INVALID_URL_SCHEME', 'URL must be a non-empty "file:" path');
      return { path: checkPath(urlPath(value)) };
    }
    const bytes = viewOf(value);
    return bytes && { path: checkPath(Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString()) };
  }
  function file(target, options) {
    const place = locate(target);
    if (!place) throw invalidType('Expected file path string or file descriptor');
    const type = options !== null && typeof options === 'object' ? normalType(options.type) : '';
    return fileBlob({ ...place, type: type || (place.path === undefined ? 'application/octet-stream' : typeForPath(place.path)) });
  }

  function statOf(ref) {
    return ref.fd === undefined ? fs.statSync(ref.path) : fs.fstatSync(ref.fd);
  }
  function fileSize(ref) {
    let total;
    try {
      const stat = statOf(ref);
      total = stat.isFile() || stat.isDirectory() ? stat.size : Infinity;
    } catch {
      total = 0;
    }
    if (ref.start === undefined) return total;
    return Math.max(0, Math.min(ref.end === undefined ? total : ref.end, total) - ref.start);
  }
  function directoryError(ref) {
    return Object.assign(coded(Error, 'EISDIR', 'Directories cannot be read like files'), { errno: -21, syscall: 'read', ...(ref.path === undefined ? { fd: ref.fd } : { path: ref.path }) });
  }
  function readSome(fd, bytes, offset, length, position) {
    for (;;) {
      try {
        return fs.readSync(fd, bytes, offset, length, position);
      } catch (error) {
        if (error.code === 'EOF') return 0;
        if (error.code !== 'EAGAIN') throw error;
        sleep(1);
      }
    }
  }
  /** The bytes of a file that has them now, in a buffer of their own. */
  function readFile(ref) {
    const fd = ref.fd === undefined ? fs.openSync(ref.path, 'r') : ref.fd;
    try {
      const stat = fs.fstatSync(fd);
      if (stat.isDirectory()) throw directoryError(ref);
      const start = ref.start || 0;
      if (stat.isFile() && stat.size > 0) {
        const bytes = new Uint8Array(Math.max(0, Math.min(ref.end === undefined ? stat.size : ref.end, stat.size) - start));
        let length = 0;
        while (length < bytes.length) {
          const quick = readPath && ref.path !== undefined ? readPath(ref.path, start + length, bytes, length, bytes.length - length) : -1;
          const count = typeof quick === 'number' && quick >= 0 ? quick : readSome(fd, bytes, length, bytes.length - length, start + length);
          if (count === 0) break;
          length += count;
        }
        return length === bytes.length ? bytes : bytes.slice(0, length);
      }
      // Pipes, devices and files that do not know their size, such as those in /proc.
      const chunks = [];
      let total = 0;
      const wanted = ref.end === undefined ? Infinity : ref.end;
      while (total < wanted) {
        const chunk = new Uint8Array(65536);
        const count = readSome(fd, chunk, 0, chunk.length, null);
        if (count === 0) break;
        chunks.push(chunk.subarray(0, count));
        total += count;
      }
      return joined(chunks, total).slice(start, ref.end);
    } finally {
      if (ref.fd === undefined) fs.closeSync(fd);
    }
  }
  function joined(chunks, total) {
    const bytes = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.length;
    }
    return bytes;
  }
  function waits(ref) {
    if (ref.fd === undefined || !pipeStream) return false;
    const stat = fs.fstatSync(ref.fd);
    return !stat.isFile() && !stat.isDirectory();
  }
  /** Like `readFile`, but lets other work go on while a pipe or terminal has nothing to give. */
  async function readLater(ref) {
    if (!waits(ref)) return readFile(ref);
    const chunks = [];
    let total = 0;
    const reader = fileStream(ref).getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return joined(chunks, total);
      chunks.push(value);
      total += value.length;
    }
  }
  function fileStream(ref) {
    if (waits(ref)) {
      let source;
      return new ReadableStream({
        start(controller) {
          source = pipeStream(ref.fd);
          let position = 0;
          const from = ref.start || 0, to = ref.end === undefined ? Infinity : ref.end;
          let open = true;
          const close = () => {
            if (open) controller.close();
            open = false;
          };
          source.on('data', chunk => {
            if (!open) return;
            const bytes = typeof chunk === 'string' ? Buffer.from(chunk) : chunk;
            const part = bytes.subarray(Math.max(0, from - position), Math.max(0, to - position));
            position += bytes.length;
            if (part.length > 0) controller.enqueue(new Uint8Array(part));
            if (position >= to) close();
          });
          source.on('end', close);
          source.on('error', error => {
            if (open) controller.error(error);
            open = false;
          });
        },
        cancel() { source.destroy?.(); },
      });
    }
    let fd = -1;
    let position = ref.start || 0;
    const close = () => {
      if (fd >= 0 && ref.fd === undefined) fs.closeSync(fd);
      fd = -1;
    };
    return new ReadableStream({
      pull(controller) {
        try {
          if (fd < 0) {
            fd = ref.fd === undefined ? fs.openSync(ref.path, 'r') : ref.fd;
            if (fs.fstatSync(fd).isDirectory()) throw directoryError(ref);
          }
          const chunk = new Uint8Array(Math.max(0, Math.min(262144, (ref.end === undefined ? Infinity : ref.end) - position)));
          const quick = readPath && ref.path !== undefined && chunk.length > 0 ? readPath(ref.path, position, chunk, 0, chunk.length) : -1;
          const count = chunk.length === 0 ? 0 : typeof quick === 'number' && quick >= 0 ? quick : readSome(fd, chunk, 0, chunk.length, position);
          if (count === 0) {
            close();
            controller.close();
            return;
          }
          position += count;
          controller.enqueue(count === chunk.length ? chunk : chunk.slice(0, count));
        } catch (error) {
          close();
          controller.error(error);
        }
      },
      cancel: close,
    }, { highWaterMark: 0 });
  }

  // ---- Blob and File ----

  /** A blob's bytes now, or undefined for anything that is not a blob. */
  function blobBytes(value) {
    if (!isBlob(value)) return undefined;
    const ref = fileOf(value);
    return ref ? readFile(ref) : nativeBytes(value) || new Uint8Array(0);
  }
  function partsOf(parts) {
    if (parts === undefined || parts === null) return [];
    if (typeof parts !== 'object' || typeof parts[Symbol.iterator] !== 'function') throw invalidType('new Blob() expects an Array');
    const list = [];
    for (const part of parts) {
      if (part === undefined || part === null) continue;
      list.push(fileRef(part) ? blobBytes(part) : part);
    }
    return list;
  }
  function optionsOf(options) {
    return { type: options !== null && typeof options === 'object' ? normalType(options.type) : '' };
  }
  function born(blob, target, own) {
    if (target.prototype !== own.prototype) setPrototypeOf(blob, target.prototype);
    return blob;
  }
  function Blob() {
    if (!new.target) throw coded(TypeError, 'ERR_ILLEGAL_CONSTRUCTOR', "Blob constructor cannot be invoked without 'new'");
    return born(new NativeBlob(partsOf(arguments[0]), optionsOf(arguments[1])), new.target, Blob);
  }
  function File(parts, name) {
    if (!new.target) throw coded(TypeError, 'ERR_ILLEGAL_CONSTRUCTOR', "File constructor cannot be invoked without 'new'");
    if (arguments.length < 2) throw invalidType('new File(bits, name) expects at least 2 arguments');
    const options = arguments[2];
    const given = options !== null && typeof options === 'object' ? options.lastModified : undefined;
    const lastModified = given === undefined ? Date.now() : Number(given) || 0;
    return born(new NativeFile(partsOf(parts), String(name), { ...optionsOf(options), lastModified }), new.target, File);
  }
  defineProperty(Blob, 'prototype', { value: proto, writable: false });
  defineProperty(File, 'prototype', { value: NativeFile.prototype, writable: false });
  setPrototypeOf(File, Blob);

  function needFile(blob) {
    const ref = fileOf(blob);
    if (!ref) throw invalidType('Cannot write to a Blob backed by bytes, which are always read-only');
    return ref;
  }
  async function readBlob(blob) {
    const ref = fileOf(blob);
    return ref ? readLater(ref) : nativeBytes(blob) || new Uint8Array(0);
  }
  function decoded(bytes) {
    const text = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString();
    return text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
  }
  /** Index arguments that are not numbers count as absent. */
  const index = value => typeof value === 'number' && !Number.isNaN(value) ? Math.trunc(value) : undefined;

  const methods = {
    async text() { return decoded(await readBlob(this)); },
    async json() {
      const text = decoded(await readBlob(this));
      if (text === '') throw new SyntaxError('Unexpected end of JSON input');
      return JSON.parse(text);
    },
    async bytes() { return readBlob(this); },
    async arrayBuffer() {
      const { buffer, byteOffset, byteLength } = await readBlob(this);
      return byteLength === buffer.byteLength ? buffer : buffer.slice(byteOffset, byteOffset + byteLength);
    },
    async formData() {
      const { type } = this;
      if (!/^(?:multipart\/form-data|application\/x-www-form-urlencoded)/i.test(type)) throw new Error('Invalid encoding');
      return new Response(await readBlob(this), { headers: { 'content-type': type } }).formData();
    },
    stream() {
      const ref = fileOf(this);
      if (ref) return fileStream(ref);
      const blob = this;
      return new ReadableStream({
        pull(controller) {
          const bytes = nativeBytes(blob);
          if (bytes && bytes.length > 0) controller.enqueue(bytes);
          controller.close();
        },
      }, { highWaterMark: 0 });
    },
    slice(start, end) {
      let type = arguments[2];
      if (typeof start === 'string') type = start;
      else if (typeof end === 'string') type = end;
      const ref = fileOf(this);
      let from = index(start) || 0;
      let to = index(end);
      if (!ref) return apply(nativeSlice, this, [from, to === undefined ? apply(nativeSize, this, []) : to, normalType(type)]);
      if (from < 0 || (to !== undefined && to < 0)) {
        const size = fileSize(ref);
        if (from < 0) from = Math.max(0, size + from);
        if (to !== undefined && to < 0) to = Math.max(0, size + to);
      }
      const base = ref.start || 0;
      const last = Math.min(ref.end === undefined ? Infinity : ref.end, to === undefined ? Infinity : base + Math.max(from, to));
      const part = { ...ref, start: base + from, type: normalType(type) || ref.type };
      if (last !== Infinity) part.end = Math.max(part.start, last);
      return fileBlob(part);
    },
    async exists() {
      const ref = fileOf(this);
      if (!ref) return true;
      try {
        const stat = statOf(ref);
        return stat.isFile() || stat.isFIFO();
      } catch {
        return false;
      }
    },
    async stat() {
      const ref = fileOf(this);
      return ref && statOf(ref);
    },
    write(data, options) {
      needFile(this);
      return write(this, data, options);
    },
    writer(options) {
      return openSink(needFile(this), options);
    },
    unlink() { return remove(needFile(this)); },
    delete() { return remove(needFile(this)); },
  };
  async function remove(ref) {
    if (ref.path === undefined) throw invalidType('Is not possible to unlink a file descriptor');
    fs.unlinkSync(ref.path);
  }
  for (const name of Object.keys(methods)) {
    defineProperty(proto, name, { value: methods[name], writable: true, enumerable: true, configurable: true });
  }
  const accessors = {
    size: {
      get size() {
        const ref = fileOf(this);
        return ref ? fileSize(ref) : apply(nativeSize, this, []);
      },
    },
    type: {
      get type() {
        const ref = fileOf(this);
        return ref ? ref.type : apply(nativeType, this, []);
      },
    },
    name: {
      get name() {
        if (names.has(this)) return names.get(this);
        const ref = fileOf(this);
        return ref && ref.path;
      },
      set name(value) {
        apply(nativeType, this, []);
        if (typeof value === 'string') names.set(this, value);
      },
    },
    lastModified: {
      get lastModified() {
        const ref = fileOf(this);
        if (!ref) return NEVER;
        try {
          return Math.trunc(statOf(ref).mtimeMs);
        } catch {
          return NEVER;
        }
      },
    },
  };
  for (const name of Object.keys(accessors)) {
    defineProperty(proto, name, { ...getOwnPropertyDescriptor(accessors[name], name), enumerable: true, configurable: true });
  }
  defineProperty(NativeFile.prototype, 'name', {
    get() { return names.has(this) ? names.get(this) : apply(nativeName, this, []); },
    set: getOwnPropertyDescriptor(proto, 'name').set, enumerable: true, configurable: true,
  });
  defineProperty(NativeFile.prototype, 'lastModified', {
    get() { return apply(nativeModified, this, []); }, enumerable: true, configurable: true,
  });
  for (const [name, value] of Object.entries({ Blob, File })) {
    defineProperty(value.prototype, 'constructor', { value, writable: true, enumerable: false, configurable: true });
    defineProperty(globalThis, name, { value, writable: true, enumerable: false, configurable: true });
  }

  // A file in a form is named after itself unless the caller names it.
  if (typeof FormData === 'function') {
    for (const method of ['append', 'set']) {
      const native = FormData.prototype[method];
      defineProperty(FormData.prototype, method, {
        value: { [method](name, value) {
          const ref = arguments.length === 2 ? fileRef(value) : undefined;
          return apply(native, this, ref && ref.path ? [name, value, ref.path.slice(ref.path.lastIndexOf('/') + 1)] : arguments);
        } }[method],
        writable: true, enumerable: true, configurable: true,
      });
    }
  }

  // ---- Writing ----

  function writeAll(fd, bytes) {
    let offset = 0;
    while (offset < bytes.length) {
      try {
        const quick = writeFd ? writeFd(fd, bytes, offset, bytes.length - offset) : -1;
        // The slower call also names what went wrong.
        offset += quick > 0 ? quick : fs.writeSync(fd, bytes, offset, bytes.length - offset);
      } catch (error) {
        if (error.code !== 'EAGAIN') throw error;
        sleep(1);
      }
    }
    return offset;
  }
  /** Runs `open`, once more after creating the missing parent directories. */
  function withParents(path, create, open) {
    try {
      return open();
    } catch (error) {
      if (error.code !== 'ENOENT' || !create || path === '') throw error;
      fs.mkdirSync(host.dirname(path), { recursive: true });
      return open();
    }
  }
  function openTarget(target, options) {
    if (target.fd !== undefined) return target.fd;
    return withParents(target.path, options.createPath, () => fs.openSync(target.path, 'w', options.mode === undefined ? 0o666 : options.mode));
  }
  function writeBytes(target, bytes, options) {
    const fd = openTarget(target, options);
    try {
      return writeAll(fd, bytes);
    } finally {
      if (target.fd === undefined) fs.closeSync(fd);
    }
  }
  async function writeStream(target, stream, options) {
    const fd = openTarget(target, options);
    let total = 0;
    try {
      for await (const chunk of stream) {
        total += writeAll(fd, viewOf(chunk) || Buffer.from(String(chunk)));
      }
      return total;
    } finally {
      if (target.fd === undefined) fs.closeSync(fd);
    }
  }
  async function writeFile(target, source, options) {
    if (waits(source)) return writeStream(target, fileStream(source), options);
    const from = statOf(source);
    if (source.path === undefined || target.path === undefined || source.start !== undefined || !from.isFile()) {
      return writeBytes(target, readFile(source), options);
    }
    let to;
    try {
      to = fs.statSync(target.path);
    } catch {}
    // Truncating the target first would lose what is to be copied.
    if (to && to.ino === from.ino && to.dev === from.dev) return from.size;
    withParents(target.path, options.createPath, () => fs.copyFileSync(source.path, target.path));
    if (options.mode !== undefined) fs.chmodSync(target.path, options.mode);
    return from.size;
  }
  async function writeMessage(target, message, options) {
    if (message.bodyUsed) throw coded(TypeError, 'ERR_BODY_ALREADY_USED', 'Body already used');
    const ref = typeof message.__homeFilePath === 'string' ? { path: message.__homeFilePath } : undefined;
    const stream = message._bodyStream;
    if (!ref && !stream) return writeBytes(target, await message.bytes(), options);
    message._bodyUsed = true;
    return ref ? writeFile(target, ref, options) : writeStream(target, stream, options);
  }
  function targetOf(destination) {
    if (isBlob(destination)) return needFile(destination);
    if (destination && (destination === process.stdout || destination === process.stderr)) return { fd: destination.fd };
    const place = locate(destination);
    if (!place) {
      throw invalidType(`The "destination" argument must be of type path, file descriptor, or Blob.${host.received(destination)}`);
    }
    return place;
  }
  function write(destination, input, given) {
    const target = targetOf(destination);
    if (input === undefined || input === null) throw invalidType('Bun.write(pathOrFdOrBlob, blob) expects a Blob-y thing to write');
    const options = { createPath: true, mode: undefined };
    if (given !== undefined && given !== null) {
      if (typeof given !== 'object') throw invalidType("Expected options to be a object for 'write'.");
      if (given.createPath !== undefined) options.createPath = Boolean(given.createPath);
      if (given.mode !== undefined) {
        if (typeof given.mode !== 'number') throw invalidType("Expected options.mode to be a number for 'write'.");
        options.mode = given.mode & 0o777;
      }
    }
    const later = run => {
      try {
        return Promise.resolve(run());
      } catch (error) {
        return Promise.reject(error);
      }
    };
    if (typeof input === 'object') {
      if (isBlob(input)) {
        const ref = fileOf(input);
        return ref ? writeFile(target, ref, options) : later(() => writeBytes(target, blobBytes(input), options));
      }
      if (input instanceof Response || input instanceof Request) return writeMessage(target, input, options);
      if (input instanceof ReadableStream) return writeStream(target, input, options);
      const bytes = viewOf(input);
      if (bytes) return later(() => writeBytes(target, bytes, options));
    }
    if (Array.isArray(input)) {
      const bytes = blobBytes(new Blob(input));
      return later(() => writeBytes(target, bytes, options));
    }
    const text = Buffer.from(`${input}`);
    return later(() => writeBytes(target, text, options));
  }

  /** Buffered writing to a file or descriptor, from its beginning and without shortening it. */
  class FileSink {
    #fd = -1;
    #owned = false;
    #chunks = [];
    #pending = 0;
    #limit = 65536;
    #scheduled;
    #held = true;
    constructor(ref, options) {
      if (ref === undefined) throw coded(TypeError, 'ERR_ILLEGAL_CONSTRUCTOR', 'FileSink is not constructable');
      this.#owned = ref.fd === undefined;
      this.#fd = this.#owned ? fs.openSync(ref.path, fs.constants.O_WRONLY | fs.constants.O_CREAT, 0o666) : ref.fd;
      this.start(options);
    }
    start(options) {
      const mark = options !== null && typeof options === 'object' ? options.highWaterMark : undefined;
      if (typeof mark === 'number' && mark > this.#limit) this.#limit = Math.min(mark, 2 ** 26);
    }
    write(data) {
      let bytes;
      if (typeof data === 'string') bytes = Buffer.from(data);
      else {
        const view = viewOf(data);
        if (!view) throw invalidType('write() expects a string, ArrayBufferView, or ArrayBuffer');
        bytes = view.slice();
      }
      if (this.#fd < 0) return true;
      if (bytes.length === 0) return 0;
      this.#chunks.push(bytes);
      this.#pending += bytes.length;
      if (this.#pending >= this.#limit) this.flush();
      else if (this.#scheduled === undefined) {
        this.#scheduled = setImmediate(() => {
          this.#scheduled = undefined;
          this.flush();
        });
        if (!this.#held) this.#scheduled.unref?.();
      }
      return bytes.length;
    }
    flush() {
      const count = this.#pending;
      if (count === 0 || this.#fd < 0) return 0;
      const chunks = this.#chunks;
      this.#chunks = [];
      this.#pending = 0;
      writeAll(this.#fd, chunks.length === 1 ? chunks[0] : joined(chunks, count));
      return count;
    }
    end() {
      if (this.#fd < 0) return 0;
      if (this.#scheduled !== undefined) clearImmediate(this.#scheduled);
      try {
        return this.flush();
      } finally {
        if (this.#owned) fs.closeSync(this.#fd);
        this.#fd = -1;
      }
    }
    close() { this.end(); }
    ref() {
      this.#held = true;
      this.#scheduled?.ref?.();
    }
    unref() {
      this.#held = false;
      this.#scheduled?.unref?.();
    }
  }
  defineProperty(FileSink.prototype, Symbol.toStringTag, { value: 'FileSink', configurable: true });
  const openSink = (ref, options) => new FileSink(ref, options);

  const standard = fd => {
    let blob;
    return () => blob ||= file(fd);
  };
  return {
    blobBytes, file, fileRef, isBlob, typeForPath, write,
    stderr: standard(2), stdin: standard(0), stdout: standard(1),
    /** How to read a pipe or terminal without holding up the program. */
    usePipes(open) { pipeStream = open; },
    useNative(native) { ({ readPath, writeFd } = native); },
  };

};
