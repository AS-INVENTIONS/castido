# Smart TV Cast Pro — Flutter Android Build Guide (4GB RAM Linux Mint)

ഈ പ്രോജക്റ്റ് നിങ്ങളുടെ 4GB RAM Linux Mint പിസിയിൽ സിസ്റ്റം ഹാംഗ് ആകാതെ എളുപ്പത്തിൽ Android APK ആക്കി മാറ്റാനുള്ള 2 വഴികൾ താഴെ കൊടുക്കുന്നു:

## രീതി 1: GitHub Actions ക്ലൗഡ് ബിൽഡ് (ഏറ്റവും എളുപ്പമുള്ളതും ശുപാർശ ചെയ്യുന്നതും)
നിങ്ങളുടെ പിസിയിൽ Android Studio-യോ Flutter SDK-യോ ഇൻസ്റ്റാൾ ചെയ്യാതെ തന്നെ GitHub-ന്റെ സെർവർ സൗജന്യമായി `.apk` നിർമ്മിച്ചു നൽകും:

1. ഈ ഫോൾഡർ (`.github/workflows/build-apk.yml` ഉൾപ്പെടെ) ഒരു പുതിയ **GitHub Repository**-ലേക്ക് അപ്‌ലോഡ് ചെയ്യുക (`git push`).
2. GitHub-ൽ നിങ്ങളുടെ Repository തുറന്ന് **Actions** ടാബിൽ ക്ലിക്ക് ചെയ്യുക.
3. **Build Flutter Android APK** എന്ന വർക്ക്ഫ്ലോ ഓട്ടോമാറ്റിക്കായി പ്രവർത്തിച്ച് ~4 മിനിറ്റിനുള്ളിൽ പൂർത്തിയാകും (അല്ലെങ്കിൽ `Run workflow` അമർത്തുക).
4. പൂർത്തിയായ ശേഷം താഴെ കാണുന്ന **Artifacts -> smart-tv-cast-pro-apks** എന്നതിൽ നിന്ന് `app-arm64-v8a-release.apk` ഡൗൺലോഡ് ചെയ്ത് ഫോണിൽ ഇൻസ്റ്റാൾ ചെയ്യുക!

---

## രീതി 2: 4GB RAM Linux Mint പിസിയിൽ VS Code മാത്രം ഉപയോഗിച്ച് ലോക്കൽ ബിൽഡ്
1. Android Studio ഇൻസ്റ്റാൾ ചെയ്യേണ്ടതില്ല; പകരം **Flutter SDK + Android Command-Line Tools** മാത്രം ഇൻസ്റ്റാൾ ചെയ്യുക.
2. `android/gradle.properties`-ൽ ഇതിനകം തന്നെ കുറഞ്ഞ RAM ക്രമീകരണങ്ങൾ (`-Xmx1536m`, `daemon=false`) ചേർത്തിട്ടുണ്ട്.
3. പ്രോജക്റ്റ് ഫോൾഡറിൽ ടെർമിനൽ തുറന്ന് താഴെ പറയുന്ന കമാൻഡുകൾ നൽകുക:
   ```bash
   flutter create --platforms=android --org com.smarttv.castpro .
   flutter pub get
   flutter build apk --release --split-per-abi
   ```
4. തയ്യാറായ APK ഫയൽ `build/app/outputs/flutter-apk/app-arm64-v8a-release.apk` എന്ന സ്ഥലത്ത് ലഭിക്കും.
