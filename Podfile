# Swift packages of Napu, installed into Napu.xcodeproj by SwiftPods (https://swiftpods.org).
# Run `xcodegen generate` to install the packages.
# Package.resolved in Napu.xcodeproj records the packages resolved by Xcode.

platform :macos, '14.0'
project 'Napu.xcodeproj'

group :napu_packages do
  spm 'https://github.com/slsrepo/Neon.git', revision: '38cf4a6a05a6aa1e038b65a16f773c77d4145efc'
  # Neon follows SwiftTreeSitter's main branch. SwiftPods materializes this commit for both Napu and Neon.
  spm 'https://github.com/ChimeHQ/SwiftTreeSitter',
      revision: 'cbe31cb3601aa29c1f64b6e4328733511126d6d5',
      override: true, submodules: true, products: ['SwiftTreeSitter']
  # Markdown Preview. swift-6.4.3-RELEASE.
  spm 'https://github.com/swiftlang/swift-cmark.git', revision: '924936d0427cb25a61169739a7660230bffa6ea6',
      products: %w[cmark-gfm cmark-gfm-extensions]

  spm 'https://github.com/tree-sitter/tree-sitter-c.git', revision: 'b780e47fc780ddc8da13afa35a3f4ed5c157823d', products: ['TreeSitterC']
  spm 'https://github.com/tree-sitter/tree-sitter-cpp.git', revision: 'c009222808634c1014f82438d4883753516a2c24', products: ['TreeSitterCPP']
  spm 'https://github.com/tree-sitter-grammars/tree-sitter-objc.git', revision: '181a81b8f23a2d593e7ab4259981f50122909fda', products: ['TreeSitterObjc']
  spm 'https://github.com/alex-pinkus/tree-sitter-swift.git', revision: '82bb3a533e0801fd2bbaa11dc49676e10bf41948', products: ['TreeSitterSwift']
  spm 'https://github.com/tree-sitter/tree-sitter-java.git', revision: 'e10607b45ff745f5f876bfa3e94fbcc6b44bdc11', products: ['TreeSitterJava']
  spm 'https://github.com/fwcd/tree-sitter-kotlin.git', revision: 'd6af96d2e23ef0a8ff5ab512864378cf08fba311', products: ['TreeSitterKotlin']
  spm 'https://github.com/tree-sitter/tree-sitter-go.git', revision: '2346a3ab1bb3857b48b29d779a1ef9799a248cd7', products: ['TreeSitterGo']
  spm 'https://github.com/tree-sitter/tree-sitter-typescript.git', revision: '75b3874edb2dc714fb1fd77a32013d0f8699989f', products: ['TreeSitterTypeScript']
  spm 'https://github.com/tree-sitter/tree-sitter-json.git', revision: '254c42a6476413b776221e03982ac8ae159eeb72', products: ['TreeSitterJSON']
  spm 'https://github.com/tree-sitter-grammars/tree-sitter-xml.git', revision: '5000ae8f22d11fbe93939b05c1e37cf21117162d', products: ['TreeSitterXML']
  spm 'https://github.com/tree-sitter/tree-sitter-html.git', revision: '73a3947324f6efddf9e17c0ea58d454843590cc0', products: ['TreeSitterHTML']
  spm 'https://github.com/tree-sitter/tree-sitter-bash.git', revision: 'a06c2e4415e9bc0346c6b86d401879ffb44058f7', products: ['TreeSitterBash']
  spm 'https://github.com/tree-sitter-grammars/tree-sitter-markdown.git', revision: '41ff24a6c775492c543b09228aeb98d1cd2b3a0f', products: ['TreeSitterMarkdown']

  # These manifests can omit their scanner when Xcode evaluates them outside the package root.
  # SwiftPods installs the pinned sources. XcodeGen references the parser, scanner and queries.
  spm 'https://github.com/tree-sitter/tree-sitter-css.git', revision: 'dda5cfc5722c429eaba1c910ca32c2c0c5bb1a3f', override: true
  spm 'https://github.com/tree-sitter/tree-sitter-javascript.git', revision: '58404d8cf191d69f2674a8fd507bd5776f46cb11', override: true
  spm 'https://github.com/tree-sitter/tree-sitter-python.git', revision: '26855eabccb19c6abf499fbc5b8dc7cc9ab8bc64', override: true
  spm 'https://github.com/tree-sitter-grammars/tree-sitter-yaml.git', revision: 'a1c4812a73ec5e089de8e441fdea3a921e8d5079', override: true, submodules: true
end

target 'Napu' do
  use :napu_packages
  spm 'https://github.com/sparkle-project/Sparkle', exact: '2.10.1', products: ['Sparkle']
end

target 'NapuStore' do
  use :napu_packages
end
