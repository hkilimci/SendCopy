# ML Kit creates these classes by their name. Its own rule keeps the classes but not their constructors, so R8 removed them
# and reading the text in pictures failed, only in the release app.
-keep class * implements com.google.firebase.components.ComponentRegistrar { <init>(); }
